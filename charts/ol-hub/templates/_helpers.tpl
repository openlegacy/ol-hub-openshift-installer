{{/* Effective Hub env: base env + the env of every enabled app (values rendered with tpl) */}}
{{- define "ol-hub.env" -}}
{{- $root := . -}}
{{- $env := dict -}}
{{- range $k, $v := .Values.env }}{{ $_ := set $env $k (tpl (toString $v) $root) }}{{ end -}}
{{- range $app, $on := .Values.apps }}
{{- if $on }}
{{- range $k, $v := (index $root.Values.integrations $app) }}{{ $_ := set $env $k (tpl (toString $v) $root) }}{{ end }}
{{- end }}
{{- end -}}
{{- range $k := keys $env | sortAlpha }}
- name: {{ $k }}
  value: {{ index $env $k | quote }}
{{- end }}
{{- range .Values.secretEnv }}
- name: {{ . }}
  valueFrom: {secretKeyRef: {name: {{ $root.Values.global.hubSecret }}, key: {{ . }}}}
{{- end }}
{{- range .Values.optionalSecretEnv }}
- name: {{ . }}
  valueFrom: {secretKeyRef: {name: {{ $root.Values.global.hubSecret }}, key: {{ . }}, optional: true}}
{{- end }}
{{- /* The key of every app that calls the Hub's internal RBAC port: OL-Integration, CoreIQ (lib/secrets.sh) */}}
{{- if or (and (index .Values.apps "ol-integration") (eq (toString .Values.global.integrationRbac) "hub")) (and (index .Values.apps "ol-coreiq") (eq (toString .Values.global.coreiqRbac) "hub")) }}
- name: OL_RBAC_APP_KEYS
  {{- /* optional: remove runs a Hub upgrade without ensure_all_secrets, so an older install may not have the key */}}
  valueFrom: {secretKeyRef: {name: {{ $root.Values.global.hubSecret }}, key: OL_RBAC_APP_KEYS, optional: true}}
{{- end }}
{{- end -}}
