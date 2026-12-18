{{/*
Expand the name of the chart.
*/}}
{{- define "jellyfin-media.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Release-scoped fullname. The Teldrive server's internal DNS name is
<fullname>-teldrive, so keep it short (<release> by default) rather than
<release>-<chart>. fullnameOverride is still available.
*/}}
{{- define "jellyfin-media.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "jellyfin-media.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "jellyfin-media.labels" -}}
helm.sh/chart: {{ include "jellyfin-media.chart" . }}
{{ include "jellyfin-media.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "jellyfin-media.selectorLabels" -}}
app.kubernetes.io/name: {{ include "jellyfin-media.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "jellyfin-media.jellyfinImage" -}}
{{- printf "%s:%s" .Values.image.repository (.Values.image.tag | default .Chart.AppVersion) }}
{{- end }}

{{- define "jellyfin-media.storageImage" -}}
{{- $tag := .Values.storage.image.tag | default (printf "%s-sha" .Chart.AppVersion) }}
{{- printf "%s:%s" .Values.storage.image.repository $tag }}
{{- end }}

{{- define "jellyfin-media.storageSecretName" -}}
{{- .Values.storage.existingSecret | default (printf "%s-storage" (include "jellyfin-media.fullname" .)) }}
{{- end }}

{{- define "jellyfin-media.localPvName" -}}
{{- printf "%s-local-disk" (include "jellyfin-media.fullname" .) }}
{{- end }}

{{- define "jellyfin-media.localClaimName" -}}
{{- .Values.localDisk.existingClaim | default (printf "%s-local-disk" (include "jellyfin-media.fullname" .)) }}
{{- end }}

{{- define "jellyfin-media.configClaimName" -}}
{{- printf "%s-config" (include "jellyfin-media.fullname" .) }}
{{- end }}

{{- define "jellyfin-media.teldriveName" -}}
{{- printf "%s-teldrive" (include "jellyfin-media.fullname" .) }}
{{- end }}

{{- define "jellyfin-media.teldriveDbName" -}}
{{- printf "%s-teldrive-db" (include "jellyfin-media.fullname" .) }}
{{- end }}

{{- define "jellyfin-media.teldriveSecretName" -}}
{{- printf "%s-teldrive" (include "jellyfin-media.fullname" .) }}
{{- end }}

{{- define "jellyfin-media.teldriveApiHost" -}}
{{- if .Values.teldrive.externalApiHost }}
{{- printf "http://%s" (.Values.teldrive.externalApiHost | trimPrefix "http://" | trimPrefix "https://") }}
{{- else }}
{{- printf "http://%s:%v" (include "jellyfin-media.teldriveName" .) .Values.teldrive.service.port }}
{{- end }}
{{- end }}

{{- define "jellyfin-media.teldriveDatabaseUrl" -}}
{{- printf "postgres://teldrive:$(POSTGRES_PASSWORD)@%s:5432/teldrive?sslmode=disable" (include "jellyfin-media.teldriveDbName" .) }}
{{- end }}
