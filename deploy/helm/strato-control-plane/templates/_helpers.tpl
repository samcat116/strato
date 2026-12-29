{{- define "strato-control-plane.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "strato-control-plane.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "strato-control-plane.labels" -}}
helm.sh/chart: {{ include "strato-control-plane.chart" . }}
{{ include "strato-control-plane.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "strato-control-plane.selectorLabels" -}}
app.kubernetes.io/name: {{ include "strato-control-plane.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "strato-control-plane.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "strato-control-plane.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.databaseHost" -}}
{{- if .Values.postgresql.enabled }}
{{- printf "%s-postgresql" .Release.Name }}
{{- else }}
{{- .Values.externalDatabase.host }}
{{- end }}
{{- end }}

{{/*
Resolvable host for the database readiness wait (nc). The bundled Postgres is an
in-cluster Service, so qualify it with the cluster domain; an external database
host is already a routable FQDN and must be used verbatim (qualifying it yields a
bogus name like `db.example.com.<ns>.svc.cluster.local`).
*/}}
{{- define "strato-control-plane.databaseWaitHost" -}}
{{- if .Values.postgresql.enabled }}
{{- printf "%s.%s.svc.cluster.local" (include "strato-control-plane.databaseHost" .) .Release.Namespace }}
{{- else }}
{{- .Values.externalDatabase.host }}
{{- end }}
{{- end }}

{{/*
Effective PostgreSQL TLS mode (disable|prefer|require) for the control plane
(DATABASE_TLS).
An explicit strato.database.tls wins. Otherwise it defaults by topology: the
bundled in-cluster Postgres serves no TLS and its traffic never leaves the
cluster, so `disable`; an external database is presumed remote, so `require`.
See issue #56.
*/}}
{{- define "strato-control-plane.databaseTLS" -}}
{{- if .Values.strato.database.tls }}
{{- .Values.strato.database.tls }}
{{- else if .Values.postgresql.enabled }}
{{- "disable" }}
{{- else }}
{{- "require" }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.databasePort" -}}
{{- if .Values.postgresql.enabled }}
{{- .Values.strato.database.port }}
{{- else }}
{{- .Values.externalDatabase.port }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.databaseName" -}}
{{- if .Values.postgresql.enabled }}
{{- .Values.strato.database.name }}
{{- else }}
{{- .Values.externalDatabase.database }}
{{- end }}
{{- end }}

{{/*
Selector labels of the bundled PostgreSQL. They deliberately do not carry the
chart's own name label, and must never change (see postgresql.yaml).
*/}}
{{- define "strato-control-plane.postgresql.selectorLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: postgresql
app.kubernetes.io/component: primary
{{- end }}

{{- define "strato-control-plane.postgresql.securityContext" -}}
# The owner of the data files on volumes that Bitnami images created.
runAsUser: 1001
runAsGroup: 1001
runAsNonRoot: true
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop:
    - ALL
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{- define "strato-control-plane.postgresql.labels" -}}
helm.sh/chart: {{ include "strato-control-plane.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{ include "strato-control-plane.postgresql.selectorLabels" . }}
{{- end }}

{{- define "strato-control-plane.databaseUsername" -}}
{{- if .Values.postgresql.enabled }}
{{- .Values.strato.database.username }}
{{- else }}
{{- .Values.externalDatabase.username }}
{{- end }}
{{- end }}

{{/*
Get the database password secret name.
When the bundled PostgreSQL is enabled this is the release credentials secret
(see credentials-secret.yaml), which postgresql.yaml also reads, so there is a
single source of truth.
*/}}
{{- define "strato-control-plane.databaseSecretName" -}}
{{- if .Values.postgresql.enabled }}
{{- printf "%s-strato-credentials" .Release.Name }}
{{- else if .Values.externalDatabase.existingSecret }}
{{- .Values.externalDatabase.existingSecret }}
{{- else }}
{{- printf "%s-external-db" (include "strato-control-plane.fullname" .) }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.databaseSecretKey" -}}
{{- if and (not .Values.postgresql.enabled) .Values.externalDatabase.existingSecret }}
{{- .Values.externalDatabase.existingSecretPasswordKey | default "password" }}
{{- else }}
{{- "db-password" }}
{{- end }}
{{- end }}

{{/*
Gateway web host (SNI for the TLS-terminated HTTPRoute serving UI + API).
Falls back to strato.externalHostname; one of the two must be set when
gateway.enabled.
*/}}
{{- define "strato-control-plane.gateway.webHost" -}}
{{- $h := default .Values.strato.externalHostname .Values.gateway.hostnames.web -}}
{{- required "gateway.enabled requires gateway.hostnames.web or strato.externalHostname" $h -}}
{{- end }}

{{/*
Gateway agents host (SNI for the TLS-passthrough route to the Envoy sidecar).
Defaults to agents.<webHost>.
*/}}
{{- define "strato-control-plane.gateway.agentsHost" -}}
{{- default (printf "agents.%s" (include "strato-control-plane.gateway.webHost" .)) .Values.gateway.hostnames.agents -}}
{{- end }}

{{/*
Gateway spire host (SNI for the TLS-passthrough route to the SPIRE server).
Defaults to spire.<webHost>.
*/}}
{{- define "strato-control-plane.gateway.spireHost" -}}
{{- default (printf "spire.%s" (include "strato-control-plane.gateway.webHost" .)) .Values.gateway.hostnames.spire -}}
{{- end }}

{{/*
TLSRoute API version. Clusters that serve the stable v1 get it, because newer
Gateway API releases deprecate v1alpha2. Older clusters, and renders without a
cluster (`helm template` without --api-versions), keep v1alpha2.
*/}}
{{- define "strato-control-plane.gateway.tlsRouteAPIVersion" -}}
{{- if .Capabilities.APIVersions.Has "gateway.networking.k8s.io/v1/TLSRoute" -}}
gateway.networking.k8s.io/v1
{{- else -}}
gateway.networking.k8s.io/v1alpha2
{{- end -}}
{{- end }}

{{/*
Name of the Gateway the routes attach to (parentRef). Defaults to the chart's
own Gateway (<fullname>) when gateway.name is unset.
*/}}
{{- define "strato-control-plane.gateway.name" -}}
{{- default (include "strato-control-plane.fullname" .) .Values.gateway.name -}}
{{- end }}

{{/*
Namespace of the Gateway the routes attach to. Defaults to the release
namespace when gateway.namespace is unset.
*/}}
{{- define "strato-control-plane.gateway.namespace" -}}
{{- default .Release.Namespace .Values.gateway.namespace -}}
{{- end }}

{{- define "strato-control-plane.gateway.tlsSecretName" -}}
{{- default (printf "%s-gateway-tls" (include "strato-control-plane.fullname" .)) .Values.gateway.tls.secretName -}}
{{- end }}

{{- define "strato-control-plane.hostname" -}}
{{- if .Values.gateway.enabled }}
{{- include "strato-control-plane.gateway.webHost" . }}
{{- else }}
{{- "localhost" }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.webauthnRelyingPartyId" -}}
{{- if .Values.strato.webauthn.relyingPartyId }}
{{- .Values.strato.webauthn.relyingPartyId }}
{{- else }}
{{- include "strato-control-plane.hostname" . }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.webauthnOrigin" -}}
{{- if .Values.strato.webauthn.relyingPartyOrigin }}
{{- .Values.strato.webauthn.relyingPartyOrigin }}
{{- else if .Values.gateway.enabled }}
{{- printf "https://%s" (include "strato-control-plane.gateway.webHost" .) }}
{{- else }}
{{- printf "http://localhost:%d" (int .Values.service.port) }}
{{- end }}
{{- end }}

{{/*
What workloads' tokens name as their issuer. SPIRE writes it into them, and the
control plane serves the public keys there, so both get the same.
*/}}
{{- define "strato-control-plane.jwtIssuer" -}}
{{- $base := .Values.strato.baseUrl | default (include "strato-control-plane.webauthnOrigin" .) }}
{{- .Values.spire.jwtIssuer | default (printf "%s/api/public/identity" (trimSuffix "/" $base)) }}
{{- end }}

{{/*
The wildcard host name of sandbox previews that the Gateway routes, without the
port. Empty when previews are off or have no HTTPS.
*/}}
{{- define "strato-control-plane.gateway.previewsHost" -}}
{{- $origin := .Values.strato.sandboxPreviews.origin }}
{{- if hasPrefix "https://*." $origin }}
{{- regexReplaceAll ":[0-9]+$" (trimPrefix "https://" $origin) "" }}
{{- end }}
{{- end }}

{{/*
Whether browsers reach the control plane over HTTPS, used to gate the Secure
session cookie + HSTS (HTTP_TLS_ENABLED). Derived from the resolved WebAuthn
origin's scheme so it can never disagree with it. This covers an explicit
https:// relyingPartyOrigin, such as TLS terminated by an external gateway.
An explicit strato.httpTlsEnabled overrides the default.
*/}}
{{- define "strato-control-plane.tlsEnabled" -}}
{{- if not (kindIs "invalid" .Values.strato.httpTlsEnabled) }}
{{- .Values.strato.httpTlsEnabled }}
{{- else if hasPrefix "https://" (include "strato-control-plane.webauthnOrigin" .) }}
{{- true }}
{{- else }}
{{- false }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.valkeyHost" -}}
{{- if .Values.valkey.enabled }}
{{- printf "%s-valkey-master" .Release.Name }}
{{- else }}
{{- required "Valkey is required for control-plane coordination: set valkey.enabled=true or provide externalValkey.host" .Values.externalValkey.host }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.valkeyPort" -}}
{{- if .Values.valkey.enabled }}
{{- 6379 }}
{{- else }}
{{- .Values.externalValkey.port | default 6379 }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.valkeySecretName" -}}
{{- if .Values.valkey.enabled }}
{{- if .Values.valkey.auth.existingSecret }}
{{- .Values.valkey.auth.existingSecret }}
{{- else }}
{{- printf "%s-valkey" .Release.Name }}
{{- end }}
{{- else }}
{{- printf "%s-external-valkey" (include "strato-control-plane.fullname" .) }}
{{- end }}
{{- end }}

{{- define "strato-control-plane.valkeySecretKey" -}}
{{- if .Values.valkey.enabled }}
{{- .Values.valkey.auth.existingSecretPasswordKey | default "redis-password" }}
{{- else }}
{{- "valkey-password" }}
{{- end }}
{{- end }}

{{/*
Whether session storage has its own Valkey endpoint. Empty host (the default)
means sessions share the coordination instance, which is the pre-split behavior.
*/}}
{{- define "strato-control-plane.sessionValkeyEnabled" -}}
{{- if .Values.sessionValkey.host }}true{{- end }}
{{- end }}

{{/*
Get the session Valkey host. Deliberately not `required`: an empty host is the
valid default, unlike the coordination endpoint which the control plane needs.
*/}}
{{- define "strato-control-plane.sessionValkeyHost" -}}
{{- .Values.sessionValkey.host }}
{{- end }}

{{- define "strato-control-plane.sessionValkeyPort" -}}
{{- .Values.sessionValkey.port | default 6379 }}
{{- end }}

{{- define "strato-control-plane.sessionValkeySecretName" -}}
{{- printf "%s-session-valkey" (include "strato-control-plane.fullname" .) }}
{{- end }}

{{- define "strato-control-plane.sessionValkeySecretKey" -}}
{{- "session-valkey-password" }}
{{- end }}

{{- define "strato-control-plane.valkey.labels" -}}
helm.sh/chart: {{ include "strato-control-plane.chart" . }}
app.kubernetes.io/name: {{ include "strato-control-plane.name" . }}-valkey
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: valkey
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Name of the Secret holding S3 credentials for image storage, or empty when the
pod should use ambient credentials (IRSA / workload identity / instance role).
An operator-supplied existingSecret wins; otherwise the chart creates one only
when an access key is set in values.
*/}}
{{- define "strato-control-plane.imageStorageSecretName" -}}
{{- if ne .Values.strato.imageStorage.backend "s3" }}
{{- else if .Values.strato.imageStorage.s3.existingSecret }}
{{- .Values.strato.imageStorage.s3.existingSecret }}
{{- else if .Values.strato.imageStorage.s3.accessKeyId }}
{{- printf "%s-image-storage" (include "strato-control-plane.fullname" .) }}
{{- end }}
{{- end }}

{{/*
Whether Prometheus-format scrape endpoints are rendered at all: the collector's
`prometheus` exporter, its container/Service port, SPIRE's telemetry listener
and its headless metrics Service.

Either consumer turns them on — an external scraper (`prometheusExport`) or the
bundled Prometheus, which scrapes the very same endpoints. Empty (falsey to
`if`) when neither is in play.
*/}}
{{- define "strato-control-plane.metricsExposed" -}}
{{- if and .Values.opentelemetry.enabled (or .Values.opentelemetry.prometheusExport.enabled .Values.opentelemetry.prometheus.enabled) -}}
true
{{- end -}}
{{- end }}

{{/*
Prometheus HTTP API the control plane queries for the Workload Identity
"Issuance" panel. An explicit `opentelemetry.prometheus.url` wins so the panel
survives disabling the bundled Prometheus; otherwise the bundled Service, or
empty when there is nothing to query.
*/}}
{{- define "strato-control-plane.prometheusQueryURL" -}}
{{- if not .Values.opentelemetry.enabled }}
{{- else if .Values.opentelemetry.prometheus.url }}
{{- .Values.opentelemetry.prometheus.url }}
{{- else if .Values.opentelemetry.prometheus.enabled }}
{{- printf "http://%s-prometheus:%v" (include "strato-control-plane.fullname" .) .Values.opentelemetry.prometheus.service.port }}
{{- end }}
{{- end }}

{{/*
prometheus.io/* discovery annotations for a scrape target, or nothing when
annotation-based discovery is off. Call with a dict: (dict "ctx" $ "port" 8889
"path" "/metrics").
*/}}
{{- define "strato-control-plane.scrapeAnnotations" -}}
{{- if .ctx.Values.opentelemetry.prometheusExport.podAnnotations }}
prometheus.io/scrape: "true"
prometheus.io/port: {{ .port | quote }}
prometheus.io/path: {{ .path | default "/metrics" | quote }}
{{- end }}
{{- end }}

{{/*
TLS parameters for the Envoy sidecar's outbound connections. Envoy's client side
stops at TLS 1.2 unless told otherwise, and X25519MLKEM768 needs TLS 1.3.
*/}}
{{- define "strato-control-plane.envoyUpstreamTLSParams" -}}
tls_params:
  tls_maximum_protocol_version: TLSv1_3
  ecdh_curves:
    {{- toYaml .Values.spire.envoy.tlsParams.ecdhCurves | nindent 4 }}
{{- end }}

{{/* Configurable HTTP probes shared by the control plane and frontend. */}}
{{- define "strato-control-plane.probe" -}}
{{- if .probe.enabled }}
{{ .kind }}Probe:
  httpGet:
    path: {{ .probe.path | default .defaultPath }}
    port: http
  {{- if hasKey .defaults "initialDelaySeconds" }}
  initialDelaySeconds: {{ .probe.initialDelaySeconds | default .defaults.initialDelaySeconds }}
  {{- end }}
  periodSeconds: {{ .probe.periodSeconds | default .defaults.periodSeconds }}
  timeoutSeconds: {{ .probe.timeoutSeconds | default .defaults.timeoutSeconds }}
  {{- if hasKey .defaults "successThreshold" }}
  successThreshold: {{ .probe.successThreshold | default .defaults.successThreshold }}
  {{- end }}
  failureThreshold: {{ .probe.failureThreshold | default .defaults.failureThreshold }}
{{- end }}
{{- end }}

{{/*
OpenTelemetry environment for a process built from the control-plane image. Call
with a dict: (dict "ctx" $ "serviceName" "strato-control-plane").
*/}}
{{- define "strato-control-plane.telemetryEnv" -}}
{{- if .ctx.Values.opentelemetry.enabled -}}
- name: OTEL_SERVICE_NAME
  value: "{{ .serviceName }}"
- name: OTEL_METRICS_ENABLED
  value: "{{ .ctx.Values.opentelemetry.metrics.enabled }}"
- name: OTEL_LOGS_ENABLED
  value: "{{ .ctx.Values.opentelemetry.logs.enabled }}"
- name: OTEL_TRACES_ENABLED
  value: "{{ .ctx.Values.opentelemetry.traces.enabled }}"
{{- if .ctx.Values.opentelemetry.collector.enabled }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: "http://{{ include "strato-control-plane.fullname" .ctx }}-otel-collector:{{ .ctx.Values.opentelemetry.collector.service.grpcPort }}"
{{- else if .ctx.Values.opentelemetry.collector.endpoint }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: "{{ .ctx.Values.opentelemetry.collector.endpoint }}"
{{- end }}
{{- else -}}
# Disable OpenTelemetry when not enabled
- name: OTEL_METRICS_ENABLED
  value: "false"
- name: OTEL_LOGS_ENABLED
  value: "false"
- name: OTEL_TRACES_ENABLED
  value: "false"
{{- end }}
{{- end }}

{{/*
A container that writes the outside DNS zone files. Call with a dict:
(dict "ctx" $ "once" true).
*/}}
{{- define "strato-control-plane.dnsExporter" -}}
image: "{{ .ctx.Values.image.repository }}:{{ .ctx.Values.image.tag | default .ctx.Chart.AppVersion }}"
imagePullPolicy: {{ .ctx.Values.image.pullPolicy }}
command:
  - "./App"
  - "dns-export"
  - "--env"
  - "production"
  - "--control-plane-url"
  - "http://{{ include "strato-control-plane.fullname" .ctx }}:{{ .ctx.Values.service.port }}"
  - "--directory"
  - "/zones"
  {{- if .once }}
  - "--once"
  {{- end }}
securityContext:
  {{- include "strato-control-plane.dnsSecurityContext" (dict) | nindent 2 }}
env:
  - name: LOG_LEVEL
    value: "{{ .ctx.Values.strato.logLevel }}"
  - name: DNS_EXPORT_TOKEN
    valueFrom:
      secretKeyRef:
        name: {{ printf "%s-strato-credentials" .ctx.Release.Name | quote }}
        key: dns-export-token
  {{- include "strato-control-plane.telemetryEnv" (dict "ctx" .ctx "serviceName" "strato-dns-exporter") | nindent 2 }}
resources:
  {{- toYaml .ctx.Values.outsideDNS.exporterResources | nindent 2 }}
volumeMounts:
  - name: zones
    mountPath: /zones
{{- end }}

{{/*
Neither the exporter nor CoreDNS needs more than its volume and its ports. Call
with the capabilities to keep.
*/}}
{{- define "strato-control-plane.dnsSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
runAsUser: 65532
capabilities:
  drop: ["ALL"]
  {{- with .add }}
  add: {{ toJson . }}
  {{- end }}
{{- end }}

{{/*
Service that holds the keys behind guest certificates: the bundled OpenBao, or
one that runs elsewhere. Empty when the control plane has none.
*/}}
{{- define "strato-control-plane.keyServiceAddress" -}}
{{- if .Values.keyService.external.address -}}
{{- .Values.keyService.external.address -}}
{{- else if .Values.keyService.enabled -}}
{{- printf "https://%s-key-service:8200" (include "strato-control-plane.fullname" .) -}}
{{- end -}}
{{- end }}

{{- define "strato-control-plane.keyServiceSecretName" -}}
{{- if and .Values.keyService.external.address (not .Values.keyService.existingSecret) -}}
{{- fail "keyService.external.address needs keyService.existingSecret: a Secret whose control-plane-secret key signs the control plane in." -}}
{{- end -}}
{{- .Values.keyService.existingSecret | default (printf "%s-key-service" (include "strato-control-plane.fullname" .)) -}}
{{- end }}

{{/*
Whether the control plane must be given the key service's CA: always for the
bundled one, and for an external one unless a public CA signed its certificate.
*/}}
{{- define "strato-control-plane.keyServiceCA" -}}
{{- if .Values.keyService.external.address -}}
{{- if .Values.keyService.external.privateCA -}}true{{- end -}}
{{- else if .Values.keyService.enabled -}}true{{- end -}}
{{- end }}
