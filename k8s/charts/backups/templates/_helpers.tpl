{{/* volumes + un PVC <cluster>-dumps par base (uid 26 = postgres dans les images CNPG) */}}
{{- define "backups.volumes" -}}
{{- $vols := .Values.volumes -}}
{{- range .Values.databases }}
{{- $vols = append $vols (dict "namespace" .namespace "pvc" (printf "%s-dumps" .cluster) "uid" 26 "gid" 26) }}
{{- end }}
{{- toYaml $vols }}
{{- end }}
