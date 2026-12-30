#!/usr/bin/env bash
# What the cluster says: why a pod does not start, how much memory is free, what a component is doing.

image_tag() { local t=${1##*/}; printf '%s' "${t#*:}"; }
quantity_mb() {   # 4G, 10Gi, 512Mi, 1073741824 -> MB
  awk -v q="$1" 'BEGIN { n=q+0; u=q; gsub(/[0-9.]/,"",u);
    f["Ki"]=1/1024; f["Mi"]=1; f["Gi"]=1024; f["Ti"]=1048576; f["K"]=f["k"]=1/1048.576; f["M"]=0.953674; f["G"]=953.674; f["T"]=953674; f[""]=1/1048576;
    printf "%d", n*f[u] }'
}

# The object behind a component: hub -> ol-hub, keycloak -> hub-enterprise-keycloak, ...
component_deploy() {
  case $1 in
    hub|ol-hub) echo ol-hub ;;
    keycloak)   echo hub-enterprise-keycloak ;;
    postgres)   echo hub-enterprise-postgres ;;
    *)          echo "$1" ;;
  esac
}

# --- One look at the namespace ----------------------------------------------------------------------------------------
# A command needs some thirty facts before it starts. Asked one by one that takes 20 seconds, so they are read at once,
# side by side, and kept (in memory only) while nothing changes: snapshot_off before the first change.
SNAP_NS=""; SNAP_SECRETS=""; SNAP_DEPLOY=""; SNAP_ROUTES=""; SNAP_REL=""; SNAP_HUB=""; SNAP_DOMAIN=""
snapshot_on() {
  local fs fd fr fh fi
  SNAP_NS=""
  exec {fs}< <(oc -n "$NAMESPACE" get secret --field-selector 'type!=helm.sh/release.v1' -o json 2>/dev/null | jq -c '[.items[] | {key:.metadata.name, value:{data:(.data // {}), notes:(.metadata.annotations // {})}}] | from_entries' 2>/dev/null)
  exec {fd}< <(oc -n "$NAMESPACE" get deploy,route -o json 2>/dev/null | jq -c '{d:([.items[] | select(.kind=="Deployment") | {key:.metadata.name, value:{ready:(.status.availableReplicas // 0), replicas:.spec.replicas, image:.spec.template.spec.containers[0].image}}] | from_entries), r:[.items[] | select(.kind=="Route") | {name:.metadata.name, host:.spec.host, to:.spec.to.name}]}' 2>/dev/null)
  exec {fr}< <(helm -n "$NAMESPACE" list -o json 2>/dev/null)
  exec {fh}< <(helm -n "$NAMESPACE" get values hub -o json 2>/dev/null)
  exec {fi}< <(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
  SNAP_SECRETS=$(cat <&"$fs"); SNAP_DEPLOY=$(cat <&"$fd"); SNAP_REL=$(cat <&"$fr"); SNAP_HUB=$(cat <&"$fh"); SNAP_DOMAIN=$(cat <&"$fi")
  exec {fs}<&- {fd}<&- {fr}<&- {fh}<&- {fi}<&-
  [[ -n "$SNAP_SECRETS" && -n "$SNAP_DEPLOY" && -n "$SNAP_REL" ]] || return 0      # not readable: every question is asked by itself, with its error
  SNAP_ROUTES=$(jq -c .r <<<"$SNAP_DEPLOY"); SNAP_DEPLOY=$(jq -c .d <<<"$SNAP_DEPLOY"); SNAP_NS=$NAMESPACE
}
snapshot_off() { SNAP_NS=""; SNAP_SECRETS=""; }
snapped() { [[ -n "$SNAP_NS" && "$SNAP_NS" == "$NAMESPACE" ]]; }

exists_deploy() {
  if snapped; then jq -e --arg n "$1" 'has($n)' <<<"$SNAP_DEPLOY" >/dev/null; else oc -n "$NAMESPACE" get deploy "$1" >/dev/null 2>&1; fi
}
deploy_field() {   # deploy_field <deployment> ready|replicas|image
  if snapped; then jq -r --arg n "$1" --arg f "$2" '.[$n][$f] // empty' <<<"$SNAP_DEPLOY"
  else oc -n "$NAMESPACE" get deploy "$1" -o json 2>/dev/null | jq -r --arg f "$2" '{ready:(.status.availableReplicas // 0), replicas:.spec.replicas, image:.spec.template.spec.containers[0].image}[$f] // empty' || true; fi
}
deploy_ready() { local n; n=$(deploy_field "$1" ready); (( ${n:-0} >= 1 )); }
exists_secret() {
  if snapped; then jq -e --arg n "$1" 'has($n)' <<<"$SNAP_SECRETS" >/dev/null; else oc -n "$NAMESPACE" get secret "$1" >/dev/null 2>&1; fi
}
secret_note() {   # secret_note <secret> <annotation>
  if snapped; then jq -r --arg n "$1" --arg a "$2" '.[$n].notes[$a] // empty' <<<"$SNAP_SECRETS"
  else oc -n "$NAMESPACE" get secret "$1" -o json 2>/dev/null | jq -r --arg a "$2" '.metadata.annotations[$a] // empty' || true; fi
}
hub_values() {   # what the release hub was installed with, {} when there is none
  local v; if snapped; then v=$SNAP_HUB; else v=$(helm -n "$NAMESPACE" get values hub -o json 2>/dev/null || true); fi
  [[ -n "$v" && "$v" != null ]] || v='{}'; printf '%s' "$v"
}

# A running pod of a component, by its app label. Not "deploy/<name>": in a 3.x install the Hub and Keycloak
# Deployments have the same selector, and oc then takes any of their pods.
running_pod() {   # running_pod <app label>
  oc -n "$NAMESPACE" get pods -l "app=$1" --field-selector=status.phase=Running -o json 2>/dev/null \
    | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'
}

# Why the newest pod with this app label is not ready, in one line: the scheduler's or the kubelet's own words
pod_problem() {   # pod_problem <app label>
  local p name phase why
  p=$(oc -n "$NAMESPACE" get pods -l "app=$1" -o json 2>/dev/null | jq -c '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last // empty')
  [[ -n "$p" ]] || { oc -n "$NAMESPACE" get events --field-selector type=Warning -o json 2>/dev/null \
      | jq -r --arg a "$1" '[.items[] | select(.involvedObject.name | startswith($a))] | sort_by(.lastTimestamp) | last | .message // "no pod yet"' | cut -c1-300; return 0; }
  name=$(jq -r .metadata.name <<<"$p"); phase=$(jq -r .status.phase <<<"$p")
  why=$(jq -r '[(.status.conditions[]? | select(.type == "PodScheduled" and .status != "True") | "not scheduled: " + (.message // "")),
      (.status.containerStatuses[]? | (.state.waiting // empty) | select(.reason != "ContainerCreating") | .reason + ": " + (.message // "")),
      (.status.containerStatuses[]? | select(.restartCount > 0) | "restarted \(.restartCount)x, last exit \(.lastState.terminated.exitCode // "?") \(.lastState.terminated.reason // "")")] | first // empty' <<<"$p")
  if [[ -z "$why" && "$phase" == Pending ]]; then
    why=$(oc -n "$NAMESPACE" get events --field-selector "involvedObject.name=$name,type=Warning" -o json 2>/dev/null | jq -r '.items | sort_by(.lastTimestamp) | last | .message // empty')
    [[ -n "$why" ]] || why="downloading the image or attaching the volume"
  fi
  printf '%s' "${why:-starting}" | tr '\n' ' ' | cut -c1-300
}

# The database job of OL-Hub runs before OL-Hub itself starts. While it cannot start or fails, the OL-Hub pod says nothing
# about it. Only this job's own events: an older job had the same name.
hub_problem() {
  local job uid active failed why=""
  job=$(oc -n "$NAMESPACE" get job ol-hub-migrate -o json 2>/dev/null) || { pod_problem ol-hub; return 0; }
  if [[ "$(jq -r '.status.succeeded // 0' <<<"$job")" != 0 ]]; then pod_problem ol-hub; return 0; fi
  read -r uid active failed < <(jq -r '"\(.metadata.uid) \(.status.active // 0) \(.status.failed // 0)"' <<<"$job")
  if (( active + failed == 0 )); then
    why=$(oc -n "$NAMESPACE" get events --field-selector "involvedObject.uid=$uid,type=Warning" -o json 2>/dev/null \
      | jq -r '.items | sort_by(.lastTimestamp // .eventTime) | last | .message // empty' | sed 's/^(combined from similar events): //; s/^Error creating: //')
    why=${why:-has no pod yet}
  else
    why=$(pod_problem ol-hub-migrate)
    if [[ "$why" == starting ]]; then
      if (( failed )); then why="failed ($failed of 3 attempts)"; else why="still running"; fi
    fi
  fi
  printf 'the database job ol-hub-migrate: %s' "$why" | tr '\n' ' ' | cut -c1-400
}

# More about a pod that failed: its last log lines
pod_last_words() {   # pod_last_words <app label>
  local pod; pod=$(oc -n "$NAMESPACE" get pods -l "app=$1" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1)
  [[ -n "$pod" ]] || return 0
  printf '  %s, last lines of its log:\n' "$pod"
  { oc -n "$NAMESPACE" logs "$pod" --previous --tail=12 2>/dev/null || oc -n "$NAMESPACE" logs "$pod" --tail=12 2>/dev/null || true; } | cut -c1-220 | sed 's/^/    /'
}

# Can a pod in this namespace open host:443 ? Always from the helper pod of lib/db.sh: a PostgreSQL pod from 3.x can
# have network rules of its own that the new pods do not have
cluster_reaches() {   # cluster_reaches <host[:port]>
  local host=${1%%:*} port=443
  [[ "$1" != *:* ]] || port=${1##*:}
  psql_pod_up || return 1
  oc -n "$NAMESPACE" exec "$PSQL_POD" -- timeout 15 bash -c "</dev/tcp/$host/$port" >/dev/null 2>&1
}

# Pull every image that does not run here yet once, before anything is changed: a wrong registry, password or tag shows now,
# and on an upgrade the old Hub is away for a shorter time. One small pod, one image after the other.
check_images() {   # check_images <image>...
  local pod=ol-check-images-$$ spec i p phase="" bad="" imgs=() a have
  have=$(oc -n "$NAMESPACE" get deploy -o json 2>/dev/null | jq -r '.items[].spec.template.spec.containers[].image' || true)
  for a in "$@"; do [[ -z "$a" ]] || grep -qxF -- "$a" <<<"$have" || in_list "$a" "${imgs[@]}" || imgs+=("$a"); done
  (( ${#imgs[@]} )) || return 0
  spec=$(printf '%s\n' "${imgs[@]}" | jq -Rn --arg n "$pod" --arg ps "$IMAGE_PULL_SECRET" --arg pp "$IMAGE_PULL_POLICY" --arg cpu "$(cpu_limit)" '
    def c($i; $img): {name:"i\($i)",image:$img,imagePullPolicy:$pp,command:["sh","-c",":"],
      securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}},
      resources:{requests:{cpu:"10m",memory:"32Mi"},limits:({memory:"256Mi"} + (if $cpu=="" then {} else {cpu:$cpu} end))}};
    [inputs | select(length > 0)] as $all | {apiVersion:"v1",kind:"Pod",metadata:{name:$n,labels:{app:"ol-check-images","app.kubernetes.io/part-of":"ol-hub"}},
    spec:{restartPolicy:"Never",automountServiceAccountToken:false,activeDeadlineSeconds:3600,terminationGracePeriodSeconds:1,
      imagePullSecrets:(if $ps=="" then [] else [{name:$ps}] end),securityContext:{runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"}},
      initContainers:[range(0; $all|length - 1) as $i | c($i; $all[$i])],containers:[c(($all|length) - 1; $all[-1])]}}')
  oc -n "$NAMESPACE" create -f - <<<"$spec" >/dev/null || { warn "the images could not be checked beforehand"; return 0; }
  for (( i = 0; i < 900; i++ )); do
    p=$(oc -n "$NAMESPACE" get pod "$pod" -o json 2>/dev/null) || p='{}'
    phase=$(jq -r '.status.phase // ""' <<<"$p")
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    # the second refusal in a row counts: a registry may be slow once
    bad=$(jq -r '[(.status.initContainerStatuses[]?, .status.containerStatuses[]?) | select(.state.waiting.reason // "" | test("ImagePullBackOff|InvalidImageName|ErrImageNeverPull")) | "\(.image): \(.state.waiting.message // .state.waiting.reason)"][0] // empty' <<<"$p")
    [[ -z "$bad" ]] || break
    (( i != 60 )) || info "still getting the images ($(pod_problem ol-check-images))"
    sleep 2
  done
  oc -n "$NAMESPACE" delete pod "$pod" --wait=false --ignore-not-found >/dev/null 2>&1 || true
  [[ -z "$bad" ]] || die "the cluster cannot get this image: $(cut -c1-400 <<<"$bad"). Check IMAGE_REGISTRY, IMAGE_PULL_SECRET and the image in images.conf, or leave that app out. $([[ "$LEGACY" == pending ]] && echo "The old OL-Hub was not touched" || echo "Nothing was installed")"
  if [[ "$phase" == Succeeded ]]; then ok "the cluster can get the ${#imgs[@]} new image(s)"
  else warn "the images could not be checked beforehand (${phase:-no pod})"; fi
}

# May this user do what the installer does? Prints what is missing; 0 = all allowed
missing_permissions() {
  local r out=()
  for r in deployments.apps services secrets configmaps persistentvolumeclaims jobs.batch routes.route.openshift.io pods; do
    [[ "$(oc auth can-i create "$r" -n "$NAMESPACE" 2>/dev/null)" == yes ]] || out+=("create $r")
  done
  [[ "$(oc auth can-i create routes.route.openshift.io --subresource=custom-host -n "$NAMESPACE" 2>/dev/null)" == yes ]] || out+=("choose the host name of a route")
  [[ "$(oc auth can-i create pods/exec -n "$NAMESPACE" 2>/dev/null)" == yes ]] || out+=("exec into pods")
  (( ${#out[@]} == 0 )) && return 0
  local IFS=,; printf '%s' "${out[*]}"; return 1
}

# The memory the new pods ask for, and what a quota leaves. The scheduler counts requests, not use.
# --- What the namespace allows ---------------------------------------------------------------------------------------
# Quotas, limit ranges, security context constraints, admission policies (Gatekeeper, Kyverno, ...): everything is shown
# to the cluster as a dry run before anything is installed, so a refusal comes with the plan and not half-way.
RULES_JSON=""      # {quotas:[..], ranges:[..]} of the namespace
namespace_rules() {
  [[ -z "$RULES_JSON" ]] || return 0
  RULES_JSON=$(oc -n "$NAMESPACE" get resourcequota,limitrange -o json 2>/dev/null | jq -c '{
      quotas:[.items[] | select(.kind=="ResourceQuota" and ((.spec.scopes // []) + [.spec.scopeSelector // empty] | length) == 0) | {name:.metadata.name, hard:(.status.hard // .spec.hard), used:(.status.used // {})}],
      ranges:[.items[] | select(.kind=="LimitRange") | .spec.limits[] | select(.type=="Container")]}' 2>/dev/null) || true
  [[ -n "$RULES_JSON" ]] || RULES_JSON='{"quotas":[],"ranges":[]}'
}
# A quota on limits.cpu refuses containers without a CPU limit. Elsewhere none is set: it only slows the start down
cpu_limit() {
  if [[ -n "$CPU_LIMIT" ]]; then printf '%s' "$CPU_LIMIT"; return 0; fi
  [[ "$DRY_RUN" != true ]] || return 0
  namespace_rules
  jq -r 'if any(.quotas[]; .hard["limits.cpu"] != null) and (any(.ranges[]; .default.cpu != null) | not) then "1" else empty end' <<<"$RULES_JSON"
}
quota_left_mb() {   # quota_left_mb requests.memory|limits.memory -> what the tightest quota leaves, or nothing
  local h u left min=""; namespace_rules
  while read -r h u; do
    [[ -n "$h" ]] || continue
    left=$(( $(quantity_mb "$h") - $(quantity_mb "$u") )); [[ -n "$min" ]] && (( min <= left )) || min=$left
  done < <(jq -r --arg k "$1" '.quotas[] | select(.hard[$k] != null) | .hard[$k] + " " + (.used[$k] // "0")' <<<"$RULES_JSON")
  printf '%s' "$min"
}
hub_needs_recreate() {   # no room in the quota for a second OL-Hub while the new one starts: stop the old one first
  RULES_JSON=""      # what is used changes during the install
  local r l; r=$(quota_left_mb requests.memory); l=$(quota_left_mb limits.memory)
  { [[ -n "$r" ]] && (( r < 1024 )); } || { [[ -n "$l" ]] && (( l < 3072 )); }
}

render_all() {   # what install would create -> rendered-*.yaml in folder $1
  ( DRY_RUN=true; GEN=$1; local a
    write_global_values_keep "$1/values.json"
    [[ "$BUNDLED_DB" != true || "$LEGACY_POSTGRES" == true ]] || helm_up postgres "$ROOT/charts/ol-postgres" --set-string "image=$IMAGE_POSTGRES" --set-string "storage.storageClass=$STORAGE_CLASS"
    [[ "$KC_MODE" != bundled ]] || helm_up keycloak "$ROOT/charts/ol-keycloak" --set-string "image=$IMAGE_KEYCLOAK"
    helm_hub
    for a in "${SELECTED_APPS[@]}"; do install_app "$a"; done ) >/dev/null
}
write_global_values_keep() {   # the values with the limits of this namespace, in another file
  GLOBAL=$1; DRY_RUN=false; write_global_values; DRY_RUN=true
}

check_cluster_rules() {
  local dir all errs new sum line job=false note=""
  if [[ -n "$IMAGE_PULL_SECRET" ]] && ! oc -n "$NAMESPACE" get secret "$IMAGE_PULL_SECRET" >/dev/null 2>&1; then
    die "the pull secret '$IMAGE_PULL_SECRET' (IMAGE_PULL_SECRET) is not in namespace $NAMESPACE. Create it: oc -n $NAMESPACE create secret docker-registry $IMAGE_PULL_SECRET --docker-server=<registry> --docker-username=<user> --docker-password=<password>"
  fi
  mkdir -p "$GEN"; dir=$(mktemp -d "$GEN/.check.XXXXXX")
  render_all "$dir" || { rm -rf "$dir"; die "the manifests could not be prepared"; }
  all="$dir/all.json"
  cat "$dir"/rendered-*.yaml | oc -n "$NAMESPACE" create --dry-run=client --validate=false -o json -f - 2>"$dir/err" \
    | jq -s '[.[] | if .kind=="List" then .items[] else . end]' > "$all" || true
  if [[ "$(jq length "$all" 2>/dev/null || echo 0)" == 0 ]]; then
    warn "could not check the rules of the namespace beforehand: $(tail -1 "$dir/err" | cut -c1-200)"; rm -rf "$dir"; return 0
  fi
  # the objects themselves, and the pods that the Deployments and the Job will make. A job left by a failed run cannot be
  # changed, only replaced, which Helm does: it is no reason to refuse.
  new=$(oc -n "$NAMESPACE" get deploy,pvc,job -o json 2>/dev/null | jq -c '[.items[] | .kind+"/"+.metadata.name]' || true)
  jq --argjson have "${new:-[]}" '{apiVersion:"v1",kind:"List",items:([.[] | select(.kind != "ConfigMap" and .kind != "Secret") | select(((.kind=="PersistentVolumeClaim" or .kind=="Job") and (.kind+"/"+.metadata.name | IN($have[]))) | not)] + [.[] | select(.spec.template.spec.containers?) |
        {apiVersion:"v1",kind:"Pod",metadata:{name:(.metadata.name+"-check"),labels:.spec.template.metadata.labels,annotations:.spec.template.metadata.annotations},
         spec:(.spec.template.spec + {restartPolicy:"Never"})}])}' "$all" > "$dir/list.json"
  oc -n "$NAMESPACE" apply --server-side --force-conflicts --field-manager=ol-hub-check --dry-run=server -f "$dir/list.json" >/dev/null 2>"$dir/err" || true
  # what one request alone takes from the quota says nothing about the sum: that is counted below
  errs=$(grep -v '^Warning' "$dir/err" | grep -iE 'forbidden|denied|violat|invalid|not allowed' | grep -viE 'exceeded quota|dry.?run' | sed 's/^Error from server[^:]*: //; s/error when [a-z]* "[^"]*": //; s/-check"/"/g' | sort -u | head -8 || true)
  if [[ -n "$errs" ]]; then
    echo; while IFS= read -r line; do echo "  - ${line:0:420}" >&2; done <<<"$errs"
    rm -rf "$dir"
    die "the rules of the cluster do not allow the objects above in namespace $NAMESPACE. Show this list to your cluster administrator (what OL-Hub needs: README.md > For the cluster administrator). Nothing was installed"
  fi
  # the sum of everything that is not there yet against the quotas. The database job of OL-Hub is short, but it runs next
  # to all the others whenever OL-Hub is there already: on a re-run, and when new apps are switched on at the end.
  namespace_rules
  if [[ "$new" == *'"Deployment/ol-hub"'* ]] || (( ${#SELECTED_APPS[@]} )); then job=true; fi
  sum=$(jq -c --argjson have "${new:-[]}" '
    def cpu: tostring | if endswith("m") then (rtrimstr("m")|tonumber)/1000 else tonumber end;
    def mem: tostring | capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$") | (.n|tonumber) * ({"":1,"Ki":1024,"Mi":1048576,"Gi":1073741824,"Ti":1099511627776,"k":1e3,"M":1e6,"G":1e9,"T":1e12}[.u] // 1);
    [.[] | select((.kind+"/"+.metadata.name) as $k | $have | index($k) | not)] as $new
    | [$new[] | select(.kind=="Deployment") | .spec.template.spec.containers[]] as $c
    | [$new[] | select(.kind=="PersistentVolumeClaim")] as $p
    | {"requests.cpu":([$c[].resources.requests.cpu // 0 | cpu]|add // 0), "requests.memory":([$c[].resources.requests.memory // 0 | mem]|add // 0),
       "limits.cpu":([$c[].resources.limits.cpu // 0 | cpu]|add // 0), "limits.memory":([$c[].resources.limits.memory // 0 | mem]|add // 0),
       "pods":([$new[]|select(.kind=="Deployment")]|length), "persistentvolumeclaims":($p|length),
       "requests.storage":([$p[].spec.resources.requests.storage | mem]|add // 0)}' "$all")
  if (( $(jq '.pods' <<<"$sum") > 0 )); then
    info "Resources:  the new pods reserve $(jq -r '"\(."requests.memory"/1073741824*10|round/10) GB memory and \(."requests.cpu"*10|round/10) CPU, with \(."requests.storage"/1073741824|round) GB of volumes"' <<<"$sum")"
  fi
  errs=$(jq -r --argjson r "$RULES_JSON" --argjson job "$job" --slurpfile all "$all" '
    def num($k): tostring | if ($k|test("cpu$")) or ($k|test("memory$|storage$")|not) then (if endswith("m") then (rtrimstr("m")|tonumber)/1000 elif endswith("k") then (rtrimstr("k")|tonumber)*1000 else tonumber end)
      else capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$") | (.n|tonumber) * ({"":1,"m":0.001,"Ki":1024,"Mi":1048576,"Gi":1073741824,"Ti":1099511627776,"k":1e3,"M":1e6,"G":1e9,"T":1e12}[.u] // 1) end;
    def show($k): if $k|test("memory$|storage$") then "\(./1073741824*10|round/10) GB" else "\(.*10|round/10)" end;
    ([$all[0][] | select($job and .kind=="Job") | .spec.template.spec.containers[].resources]) as $j
    | (with_entries(.key as $k | .value += (if $k=="pods" then ($j|length)
        elif $k|test("^(requests|limits)[.](cpu|memory)$") then ([$j[] | getpath($k|split(".")) // 0 | num($k)] | add // 0) else 0 end))) as $need | $r.quotas[] | .name as $q | .used as $u | .hard | to_entries[]
    | (if .key=="cpu" then "requests.cpu" elif .key=="memory" then "requests.memory" elif .key=="count/pods" then "pods" else .key end) as $k
    | select($need[$k] != null and $need[$k] > 0) | ((.value|num($k)) - (($u[.key] // "0")|num($k))) as $free
    | select($need[$k] > $free) | "\($k): \($need[$k]|show($k)) needed, \($free|show($k)) free (quota \($q))"' <<<"$sum")
  if [[ -n "$errs" ]]; then
    while IFS= read -r line; do echo "  - $line" >&2; done <<<"$errs"
    rm -rf "$dir"
    [[ "$job" != true ]] || note=" The numbers include the short database job of OL-Hub (0.5 GB memory), which runs before each start of OL-Hub."
    die "the quota of namespace $NAMESPACE is too small. Ask your cluster administrator to raise it, or select fewer apps.$note Nothing was installed"
  fi
  rm -rf "$dir"
  ok "the rules and quotas of the namespace accept everything that will be installed (checked with a dry run)"
}

# --- Room on the nodes ------------------------------------------------------------------------------------------------
# A dry run and a quota say nothing about the nodes, and a normal user may not look at them. So the scheduler is asked: one
# small pod for each new part, with the CPU and memory that part reserves. What counts is whether it gets a node; then the pods
# are deleted. Used before an upgrade stops the 3.x OL-Hub: its place is counted, because it is free by then.
room_pods() { oc -n "$NAMESPACE" get pods -l "openlegacy.com/room-check=$$" -o json 2>/dev/null || printf '{"items":[]}'; }
room_pods_down() { oc -n "$NAMESPACE" delete pods -l "openlegacy.com/room-check=$$" --wait=false --ignore-not-found >/dev/null 2>&1 || true; }
room_pods_up() {   # room_pods_up < [{part, image, requests, limits, node}]: node = only there
  jq -c --arg id "$$" --arg ps "$IMAGE_PULL_SECRET" '{apiVersion:"v1",kind:"List",items:[.[] | {apiVersion:"v1",kind:"Pod",
      metadata:{name:"ol-check-room-\($id)-\(.part)",labels:{app:"ol-check-room","openlegacy.com/room-check":$id,"app.kubernetes.io/part-of":"ol-hub"},annotations:{"openlegacy.com/part":.part}},
      spec:({restartPolicy:"Never",automountServiceAccountToken:false,activeDeadlineSeconds:1200,terminationGracePeriodSeconds:0,
        imagePullSecrets:(if $ps=="" then [] else [{name:$ps}] end),securityContext:{runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"}},
        containers:[{name:"room",image:.image,imagePullPolicy:"IfNotPresent",command:["sh","-c","sleep 1200"],
          securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}},resources:{requests:.requests,limits:.limits}}]}
        + (if .node then {affinity:{nodeAffinity:{requiredDuringSchedulingIgnoredDuringExecution:{nodeSelectorTerms:[{matchFields:[{key:"metadata.name",operator:"In",values:[.node]}]}]}}}} else {} end))}]}' \
    | oc -n "$NAMESPACE" create -f - 2>&1 >/dev/null
}
room_wait() {   # until the scheduler has answered for every pod -> the parts without a node, one per line. 1 = no answer
  local i p
  for (( i = 0; i < 30; i++ )); do
    p=$(room_pods)
    if jq -e '(.items | length) > 0 and all(.items[]; .spec.nodeName != null or any(.status.conditions[]?; .type == "PodScheduled" and .reason == "Unschedulable"))' <<<"$p" >/dev/null; then
      jq -r '.items[] | select(.spec.nodeName == null) | .metadata.annotations["openlegacy.com/part"]' <<<"$p"; return 0
    fi
    sleep 1
  done
  return 1
}

check_room() {
  local dir want old left short i ev why note=""
  mkdir -p "$GEN"; dir=$(mktemp -d "$GEN/.check.XXXXXX")
  if render_all "$dir"; then
    want=$(cat "$dir"/rendered-*.yaml | oc -n "$NAMESPACE" create --dry-run=client --validate=false -o json -f - 2>/dev/null | jq -sc '
      def cpu: tostring | if endswith("m") then rtrimstr("m")|tonumber else tonumber*1000 end;
      def mem: tostring | capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$") | (.n|tonumber) * ({"":1,"Ki":1024,"Mi":1048576,"Gi":1073741824,"k":1e3,"M":1e6,"G":1e9}[.u] // 1);
      [.[] | if .kind=="List" then .items[] else . end | select(.kind=="Deployment") | .metadata.name as $n | .spec.template.spec.containers as $c
        | {part:$n, image:$c[0].image, limits:($c[0].resources.limits // {}),
           cpu:([$c[].resources.requests.cpu // 0 | cpu] | add), mem:([$c[].resources.requests.memory // 0 | mem] | add)}
        | .requests = {cpu:"\(.cpu)m", memory:"\(.mem|floor)"}]') || want=""
  fi
  rm -rf "$dir"
  # what the 3.x OL-Hub gives back, and where. By its ReplicaSet: the Keycloak of 3.x has the same app label
  old=$(oc -n "$NAMESPACE" get pods --field-selector=status.phase=Running -o json 2>/dev/null | jq -c '
      def cpu: tostring | if endswith("m") then rtrimstr("m")|tonumber else tonumber*1000 end;
      def mem: tostring | capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$") | (.n|tonumber) * ({"":1,"Ki":1024,"Mi":1048576,"Gi":1073741824,"k":1e3,"M":1e6,"G":1e9}[.u] // 1);
      [.items[] | select(any(.metadata.ownerReferences[]?; .kind == "ReplicaSet" and (.name | test("^hub-enterprise-[a-z0-9]+$")))) | {node:.spec.nodeName,
        cpu:([.spec.containers[].resources.requests.cpu // 0 | cpu] | add), mem:([.spec.containers[].resources.requests.memory // 0 | mem] | add)}]
      | first // {node:null,cpu:0,mem:0}') || old='{"node":null,"cpu":0,"mem":0}'
  if [[ -z "$want" || "$want" == '[]' ]]; then warn "could not check beforehand whether the nodes have room"; return 0; fi
  if ! why=$(room_pods_up <<<"$want") || ! left=$(room_wait); then
    why=${why%%$'\n'*}
    room_pods_down; warn "could not check beforehand whether the nodes have room${why:+: ${why:0:200}}"; return 0; fi
  if [[ -n "$left" ]]; then      # does the cluster add a node by itself? The autoscaler says so in an event
    i=$((SECONDS + 25))
    while (( SECONDS < i )); do
      ev=$(oc -n "$NAMESPACE" get events -o json 2>/dev/null | jq -r --arg p "ol-check-room-$$-" '[.items[] | select(.involvedObject.name | startswith($p)) | .reason] | if index("TriggeredScaleUp") then "up" elif index("NotTriggerScaleUp") then "no" else "" end' || true)
      [[ -z "$ev" ]] || break
      sleep 1
    done
    if [[ "$ev" == up ]]; then
      info "the cluster is adding a node"
      for (( i = 0; i < 60; i++ )); do left=$(room_wait) || true; [[ -n "$left" ]] || break; sleep 10; done
    fi
  fi
  if [[ -n "$left" ]]; then      # the parts that do not fit now: is the place of the old OL-Hub enough for them?
    why=$(room_pods | jq -r '[.items[] | select(.spec.nodeName == null) | .status.conditions[]? | select(.type == "PodScheduled") | .message][0] // empty' | cut -c1-300)
    short=$(jq -c --argjson old "$old" --argjson left "$(jq -Rsc 'split("\n") | map(select(length > 0))' <<<"$left")" '
      reduce (.[] | select(.part | IN($left[]))) as $p ({cpu:$old.cpu, mem:$old.mem, no:[], all:{cpu:0,mem:0}};
        .all.cpu += $p.cpu | .all.mem += $p.mem
        | if $p.cpu <= .cpu and $p.mem <= .mem then .cpu -= $p.cpu | .mem -= $p.mem else .no += [$p] end)' <<<"$want")
    if [[ "$(jq '.no | length' <<<"$short")" == 0 ]]; then left=""
    elif [[ "$(jq -r '.node // empty' <<<"$old")" != "" ]]; then
      # what they need beyond that place must be free on the same node. The parts that got a node keep it meanwhile
      while IFS= read -r i; do [[ -z "$i" ]] || oc -n "$NAMESPACE" delete pod "ol-check-room-$$-$i" --ignore-not-found >/dev/null 2>&1 || true; done <<<"$left"
      ev=$(jq -c --argjson old "$old" --argjson want "$want" '[{part:"rest", image:$want[0].image, limits:{}, node:$old.node,
        requests:{cpu:"\([.all.cpu - $old.cpu, 0] | max)m", memory:"\([.all.mem - $old.mem, 0] | max | floor)"}}
        | .limits = (if any($want[]; .limits.cpu) then {cpu:([.requests.cpu, "1"] | if (.[0]|rtrimstr("m")|tonumber) > 1000 then .[0] else .[1] end)} else {} end) + {memory:(if (.requests.memory|tonumber) > 1073741824 then .requests.memory else "1Gi" end)}]' <<<"$short")
      if room_pods_up <<<"$ev" >/dev/null && ev=$(room_wait) && ! grep -qx rest <<<"$ev"; then left=""; fi
    fi
  fi
  room_pods_down
  if [[ -z "$left" ]]; then ok "the nodes have room for the new pods"; return 0; fi
  while IFS=$'\t' read -r i ev; do echo "  - no node has room for $(app_name "$i"): it reserves $ev" >&2; done < <(
    jq -r '.no[] | "\(.part)\t\(.cpu/1000*100|round/100) CPU and \(.mem/1073741824*10|round/10) GB memory"' <<<"$short")
  [[ -z "$why" ]] || echo "    the cluster says: $why" >&2
  die "the cluster has too little free CPU or memory for the upgrade, also when the old OL-Hub is stopped. Stop something else, ask your cluster administrator for another node, or select fewer apps (OL Integration is always needed). The old OL-Hub was not touched and keeps running. CHECK_ROOM=false skips this check"
}

# --- Network policies ------------------------------------------------------------------------------------------------
# auto: only where the namespace already blocks incoming traffic by default. Outgoing traffic (your own database,
# Keycloak, the systems behind your APIs) is yours to open: the installer cannot know the addresses.
network_policies() {
  local want=$NETWORK_POLICIES items out egress=false
  items=$(oc -n "$NAMESPACE" get networkpolicy -o json 2>/dev/null) || items='{"items":[]}'
  if [[ "$want" == auto ]]; then
    # a policy that selects every pod of the namespace, and is not ours
    jq -e 'any(.items[]; (.spec.podSelector // {}) == {})' <<<"$items" >/dev/null || return 0
    want=true
  fi
  [[ "$want" == true ]] || return 0
  # a rule about outgoing traffic blocks everything it does not name: only where that is blocked already
  ! jq -e 'any(.items[]; (.spec.podSelector // {}) == {} and ((.spec.policyTypes // []) | index("Egress")))' <<<"$items" >/dev/null || egress=true
  jq -n --argjson eg "$egress" --argjson apps "$(printf '%s\n' ol-hub ol-hub-migrate hub-enterprise hub-enterprise-postgres hub-enterprise-keycloak ol-psql ol-copy-files "${APP_ORDER[@]}" "${APP_ALIAS[@]}" | jq -R . | jq -cs 'unique')" '
    {matchExpressions:[{key:"app",operator:"In",values:$apps}]} as $ours
    | {apiVersion:"v1",kind:"List",items:[
      {apiVersion:"networking.k8s.io/v1",kind:"NetworkPolicy",metadata:{name:"ol-hub-internal",labels:{"app.kubernetes.io/part-of":"ol-hub"}},
       spec:({podSelector:$ours,policyTypes:["Ingress"],ingress:[{from:[{podSelector:$ours}]}]} + if $eg then {policyTypes:["Ingress","Egress"],
        egress:[{to:[{podSelector:$ours}]},
          {to:[{namespaceSelector:{matchLabels:{"kubernetes.io/metadata.name":"openshift-dns"}}}],ports:[{protocol:"UDP",port:5353},{protocol:"TCP",port:5353}]}]} else {} end)},
      {apiVersion:"networking.k8s.io/v1",kind:"NetworkPolicy",metadata:{name:"ol-hub-from-router",labels:{"app.kubernetes.io/part-of":"ol-hub"}},
       spec:{podSelector:$ours,policyTypes:["Ingress"],ingress:[{from:[
          {namespaceSelector:{matchLabels:{"network.openshift.io/policy-group":"ingress"}}},
          {namespaceSelector:{matchLabels:{"policy-group.network.openshift.io/ingress":""}}},
          {namespaceSelector:{matchLabels:{"policy-group.network.openshift.io/host-network":""}}}]}]}}]}' > "$GEN/network-policies.json"
  out=$(oc -n "$NAMESPACE" apply -f "$GEN/network-policies.json" 2>&1) ||
    die "the namespace blocks network traffic, and your user may not add the rules OL-Hub needs. Ask your cluster administrator to apply generated/network-policies.json, then set NETWORK_POLICIES=false and run again. (${out:0:200})"
  [[ "$egress" != true || ( "$BUNDLED_DB" == true && "$KC_MODE" != external ) ]] ||
    warn "outgoing traffic is blocked in $NAMESPACE: your administrator must open it to your own database / Keycloak"
  ok "network policies: the parts of OL-Hub reach each other, and the router reaches them"
}

check_storage_class() {
  [[ "$LEGACY" == no ]] || return 0
  local sc; sc=$(oc get storageclass -o json 2>/dev/null) || return 0     # not allowed to look
  if [[ -n "$STORAGE_CLASS" ]]; then
    jq -e --arg s "$STORAGE_CLASS" 'any(.items[]; .metadata.name == $s)' <<<"$sc" >/dev/null ||
      die "STORAGE_CLASS '$STORAGE_CLASS' does not exist. Available: $(jq -r '[.items[].metadata.name] | join(" ")' <<<"$sc")"
  else
    jq -e 'any(.items[]; .metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true")' <<<"$sc" >/dev/null ||
      die "the cluster has no default storage class: set STORAGE_CLASS in $(basename "$CONF_FILE"). Available: $(jq -r '[.items[].metadata.name] | join(" ")' <<<"$sc")"
  fi
}
