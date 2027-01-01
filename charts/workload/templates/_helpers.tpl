{{/*
Release-qualified fullname, respecting fullnameOverride.
*/}}
{{- define "workload.fullname" -}}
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

{{/*
Namespace of the release.
*/}}
{{- define "workload.namespace" -}}
{{- .Release.Namespace }}
{{- end }}

{{/*
Standard Kubernetes labels for every resource.
*/}}
{{- define "workload.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{ include "workload.podLabels" . }}
{{- end }}

{{/*
Labels for the pod template. Leaves out helm.sh/chart and managed-by so a chart
version bump alone does not restart every pod.
*/}}
{{- define "workload.podLabels" -}}
{{ include "workload.selectorLabels" . }}
{{- with .Values.image.tag }}
app.kubernetes.io/version: {{ regexReplaceAll "[^A-Za-z0-9._-]" (toString .) "_" | trunc 63 | trimSuffix "-" | trimSuffix "_" | trimSuffix "." | quote }}
{{- end }}
{{- if .Values.deploymentTarget }}
platform.stonekey.xyz/target: {{ .Values.deploymentTarget }}
{{- end }}
{{- if .Values.partOf }}
app.kubernetes.io/part-of: {{ .Values.partOf }}
{{- end }}
{{- if .Values.team }}
app.kubernetes.io/team: {{ .Values.team }}
{{- end }}
{{- with .Values.global.env }}
stonekey.xyz/env: {{ . | quote }}
{{- end }}
{{- with .Values.global.region }}
stonekey.xyz/region: {{ . | quote }}
{{- end }}
{{- with .Values.global.providerRegion }}
stonekey.xyz/provider-region: {{ . | quote }}
{{- end }}
{{- with .Values.global.placementMode }}
stonekey.xyz/placement: {{ . | quote }}
{{- end }}
{{- end }}

{{/*
Selector labels used by Deployment matchLabels and Service selector.
The name is the service's, not this chart's: tools such as the traffic map show it.
*/}}
{{- define "workload.selectorLabels" -}}
app.kubernetes.io/name: {{ .Release.Name | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Fully-qualified image reference.
Builds: <registry>/<repositoryBase>/<name>:<tag>[@<digest>]
*/}}
{{- define "workload.image" -}}
{{- $repo := .Values.image.name }}
{{- if .Values.image.repositoryBase }}
{{- $repo = printf "%s/%s" .Values.image.repositoryBase .Values.image.name }}
{{- end }}
{{- if .Values.global.imageRegistry }}
{{- $repo = printf "%s/%s" .Values.global.imageRegistry $repo }}
{{- end }}
{{- printf "%s:%s" $repo .Values.image.tag }}
{{- with .Values.image.digest }}@{{ . }}{{ end }}
{{- end }}

{{/*
OTel environment variables.
*/}}
{{- define "workload.otelEnv" -}}
{{- if and .Values.otel.enabled .Values.otel.envVars }}
- name: HOST_IP
  valueFrom:
    fieldRef:
      fieldPath: status.hostIP
- name: OTEL_SERVICE_NAME
  value: {{ default (include "workload.fullname" .) .Values.otel.serviceName | quote }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: {{ .Values.otel.endpoint | quote }}
- name: OTEL_EXPORTER_OTLP_PROTOCOL
  value: {{ .Values.otel.protocol | quote }}
- name: OTEL_RESOURCE_ATTRIBUTES
  value: "service.name={{ default (include "workload.fullname" .) .Values.otel.serviceName }},service.namespace={{ include "workload.namespace" . }},service.version={{ .Values.image.tag }}"
- name: OTEL_TRACES_EXPORTER
  value: {{ .Values.otel.traces.exporter | quote }}
- name: OTEL_METRICS_EXPORTER
  value: {{ .Values.otel.metrics.exporter | quote }}
- name: OTEL_LOGS_EXPORTER
  value: {{ .Values.otel.logs.exporter | quote }}
{{- end }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "workload.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "workload.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Lowest replica count the workload can run at: autoscaling.minReplicas with an HPA,
replicaCount otherwise.
*/}}
{{- define "workload.minReplicas" -}}
{{- if .Values.autoscaling.enabled }}
{{- int .Values.autoscaling.minReplicas }}
{{- else }}
{{- int .Values.replicaCount }}
{{- end }}
{{- end }}

{{/*
Whether a PDB is rendered ("true" or "").
*/}}
{{- define "workload.pdbEnabled" -}}
{{- if and .Values.pdb.enabled (ge (int (include "workload.minReplicas" .)) 2) }}true{{- end }}
{{- end }}

{{/*
Probe handler keys. Exactly one may be set per probe.
*/}}
{{- define "workload.probeHandlerKeys" -}}
{{- list "httpGet" "tcpSocket" "exec" "grpc" | toJson }}
{{- end }}

{{/*
Render a probe body. Expects (dict "probe" <probe values> "fallback" <probe values or nil>).
When the probe has no handler, the handler from "fallback" is used.
*/}}
{{- define "workload.probe" -}}
{{- $probe := omit .probe "enabled" }}
{{- $keys := include "workload.probeHandlerKeys" . | fromJsonArray }}
{{- $hasHandler := false }}
{{- range $keys }}{{- if index $probe . }}{{- $hasHandler = true }}{{- end }}{{- end }}
{{- if and (not $hasHandler) .fallback }}
{{- range $keys }}
{{- if index $.fallback . }}{{- $_ := set $probe . (index $.fallback .) }}{{- end }}
{{- end }}
{{- end }}
{{- range $k, $v := $probe }}{{- if kindIs "invalid" $v }}{{- $_ := unset $probe $k }}{{- end }}{{- end }}
{{- toYaml $probe }}
{{- end }}

{{/*
Volume name for a writable path, e.g. /var/cache/nginx -> rw-var-cache-nginx.
*/}}
{{- define "workload.writableVolumeName" -}}
{{- printf "rw-%s" (regexReplaceAll "[^a-z0-9]+" (lower .) "-" | trimAll "-") | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
All writable paths: /tmp (when writableTmp) followed by writablePaths.
*/}}
{{- define "workload.writablePaths" -}}
{{- $paths := list }}
{{- if .Values.writableTmp }}{{- $paths = append $paths "/tmp" }}{{- end }}
{{- range .Values.writablePaths }}{{- $paths = append $paths . }}{{- end }}
{{- toJson $paths }}
{{- end }}

{{/*
Pod volumes.
*/}}
{{- define "workload.volumes" -}}
{{- range (include "workload.writablePaths" . | fromJsonArray) }}
- name: {{ include "workload.writableVolumeName" . }}
  emptyDir: {}
{{- end }}
{{- range $i, $name := .Values.global.secrets }}
- name: platform-secret-{{ $i }}
  csi:
    driver: secrets-store.csi.k8s.io
    readOnly: true
    volumeAttributes:
      secretProviderClass: {{ $name }}-secret
{{- end }}
{{- with .Values.extraVolumes }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Container volume mounts.
*/}}
{{- define "workload.volumeMounts" -}}
{{- range (include "workload.writablePaths" . | fromJsonArray) }}
- name: {{ include "workload.writableVolumeName" . }}
  mountPath: {{ . }}
{{- end }}
{{- range $i, $name := .Values.global.secrets }}
- name: platform-secret-{{ $i }}
  mountPath: /secrets/{{ $name }}
  readOnly: true
{{- end }}
{{- with .Values.extraVolumeMounts }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Regional hostname: <fullname>.<namespace>.<region>.<domain>. Empty without domain or region.
*/}}
{{- define "workload.regionalHostname" -}}
{{- if and .Values.global.domain .Values.global.region }}
{{- printf "%s.%s.%s.%s" (include "workload.fullname" .) (include "workload.namespace" .) .Values.global.region .Values.global.domain }}
{{- end }}
{{- end }}

{{/*
Global hostname: <fullname>.<namespace>.global.<domain>. Empty without domain.
*/}}
{{- define "workload.globalHostname" -}}
{{- if .Values.global.domain }}
{{- printf "%s.%s.global.%s" (include "workload.fullname" .) (include "workload.namespace" .) .Values.global.domain }}
{{- end }}
{{- end }}

{{/*
HTTPRoute hostnames as a JSON list: regional, then global. Always derived, so a service can't take another's.
*/}}
{{- define "workload.httpRouteHostnames" -}}
{{- $hosts := list }}
{{- with (include "workload.regionalHostname" .) }}{{- $hosts = append $hosts . }}{{- end }}
{{- with (include "workload.globalHostname" .) }}{{- $hosts = append $hosts . }}{{- end }}
{{- $hosts | toJson }}
{{- end }}

{{/*
HTTPRoute rules as a JSON list. Generates the default rule when none is given. Every rule passes on the caller's address
as the gateway knows it, and nothing a caller wrote, and sets the x-stonekey-region response header when global.region is
set. An existing filter of the same type on a rule is extended (Gateway API allows one per rule).
*/}}
{{- define "workload.httpRouteRules" -}}
{{- $rules := list }}
{{- if .Values.httpRoute.rules }}
{{- $rules = deepCopy .Values.httpRoute.rules }}
{{- else }}
{{- $rules = list (dict "backendRefs" (list (dict "name" (include "workload.fullname" .) "port" (int .Values.service.port)))) }}
{{- end }}
{{- $headers := list (dict "type" "RequestHeaderModifier" "name" "X-Forwarded-For" "value" "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%") }}
{{- with .Values.global.region }}
{{- $headers = append $headers (dict "type" "ResponseHeaderModifier" "name" "x-stonekey-region" "value" .) }}
{{- end }}
{{- range $rule := $rules }}
{{- range $h := $headers }}
{{- $key := untitle $h.type }}
{{- $header := pick $h "name" "value" }}
{{- $filters := list }}
{{- $found := false }}
{{- range $f := ($rule.filters | default list) }}
{{- if eq $f.type $h.type }}
{{- $found = true }}
{{- $modifier := index $f $key | default dict }}
{{- $set := list }}
{{- range ($modifier.set | default list) }}{{- if ne (lower .name) (lower $h.name) }}{{- $set = append $set . }}{{- end }}{{- end }}
{{- $_ := set $modifier "set" (append $set $header) }}
{{- $_ := set $f $key $modifier }}
{{- end }}
{{- $filters = append $filters $f }}
{{- end }}
{{- if not $found }}
{{- $filters = append $filters (dict "type" $h.type $key (dict "set" (list $header))) }}
{{- end }}
{{- $_ := set $rule "filters" $filters }}
{{- end }}
{{- end }}
{{- toJson $rules }}
{{- end }}

{{/*
Whether DNS records are rendered ("true" or ""). Needs the HTTPRoute to be rendered and a domain.
*/}}
{{- define "workload.dnsEnabled" -}}
{{- if and .Values.dns.enabled .Values.httpRoute.enabled .Values.httpRoute.parentRefs .Values.global.domain }}true{{- end }}
{{- end }}

{{/*
Validation. Fails with a clear error for invalid inputs.
*/}}
{{- define "workload.validate" -}}
{{- $v := .Values }}
{{- if not (has $v.workloadType (list "deployment" "statefulset" "job" "cronjob")) }}
{{- fail (printf "workloadType must be one of: deployment, statefulset, job, cronjob. Got: %s" $v.workloadType) }}
{{- end }}
{{- if ne $v.workloadType "deployment" }}
{{- fail (printf "workloadType %q is not implemented yet; only \"deployment\" renders today" $v.workloadType) }}
{{- end }}
{{- if not $v.image.name }}
{{- fail "image.name is required" }}
{{- end }}
{{- if not $v.image.tag }}
{{- fail "image.tag is required" }}
{{- end }}
{{- if hasKey $v "serviceAccountName" }}
{{- fail "serviceAccountName was replaced by serviceAccount.name (set serviceAccount.create=false to use an existing ServiceAccount)" }}
{{- end }}

{{- /* Placement. The renderer checks regions against its registry; the chart enforces the unlock rule. */}}
{{- $regions := $v.placement.regions | default list }}
{{- if not $regions }}
{{- fail "placement.regions must not be empty; use [global] (the default) or a list of regions with placement.regionalUnlock" }}
{{- end }}
{{- if and (has "global" $regions) (gt (len $regions) 1) }}
{{- fail (printf "placement.regions mixes \"global\" with explicit regions (%s); use [global] alone or list regions only" (join ", " $regions)) }}
{{- end }}
{{- if and (not (has "global" $regions)) (not $v.placement.regionalUnlock) }}
{{- fail (printf "placement.regions=[%s] opts out of global placement and needs placement.regionalUnlock: \"<reason>\" (global is the default)" (join ", " $regions)) }}
{{- end }}
{{- with $v.global.placementMode }}
{{- if not (has . (list "global" "regional")) }}
{{- fail (printf "global.placementMode must be global or regional. Got: %s" .) }}
{{- end }}
{{- end }}
{{- if and $v.global.region $v.global.regions (not (has $v.global.region $v.global.regions)) }}
{{- fail (printf "global.region %s is not in global.regions [%s]" $v.global.region (join ", " $v.global.regions)) }}
{{- end }}

{{- /* Hostnames */}}
{{- if and $v.httpRoute.enabled $v.httpRoute.parentRefs (not $v.global.domain) }}
{{- fail "httpRoute needs global.domain (set by the platform): a route without a hostname would match every service's traffic" }}
{{- end }}
{{- range (include "workload.httpRouteHostnames" . | fromJsonArray) }}
{{- if gt (len .) 253 }}
{{- fail (printf "hostname %s is longer than 253 characters" .) }}
{{- end }}
{{- end }}

{{- /* DNS */}}
{{- if include "workload.dnsEnabled" . }}
{{- if not $v.dns.target }}
{{- fail "dns.target is required to render DNS records (the regional ingress load balancer hostname, set by the target overlay); set dns.enabled=false to skip DNS" }}
{{- end }}
{{- if not $v.global.region }}
{{- fail "global.region is required to render DNS records" }}
{{- end }}
{{- if not (has ($v.dns.geoProvider | default "aws") (list "aws" "none")) }}
{{- fail (printf "dns.geoProvider must be aws or none. Got: %s" $v.dns.geoProvider) }}
{{- end }}
{{- range ($v.global.geo.continents | default list) }}
{{- if not (has . (list "AF" "AN" "AS" "EU" "NA" "OC" "SA")) }}
{{- fail (printf "global.geo.continents: %s is not a Route 53 continent code (AF AN AS EU NA OC SA)" .) }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Rights. The cluster refuses these too; here the team hears it before a deploy. */}}
{{- $pod := $v.podSecurityContext | default dict }}
{{- $box := $v.securityContext | default dict }}
{{- $nonRoot := get $pod "runAsNonRoot" }}
{{- if kindIs "bool" (get $box "runAsNonRoot") }}{{- $nonRoot = $box.runAsNonRoot }}{{- end }}
{{- $root := ne (toString $nonRoot) "true" }}
{{- range list $pod $box }}
{{- $user := get . "runAsUser" }}
{{- if and (not (kindIs "invalid" $user)) (ne (toString $user) "") (eq (int $user) 0) }}{{- $root = true }}{{- end }}
{{- end }}
{{- if $root }}
{{- fail "a service can't run as root: keep runAsNonRoot true, and runAsUser anything but 0, in securityContext and podSecurityContext" }}
{{- end }}
{{- if eq (toString (get $box "privileged")) "true" }}
{{- fail "a service can't be privileged: that gives it the whole machine. Remove securityContext.privileged" }}
{{- end }}
{{- range $key, $_ := ($v.serviceAccount.annotations | default dict) }}
{{- if regexMatch "^(eks\\.amazonaws\\.com|iam\\.gke\\.io|azure\\.workload\\.identity)/" $key }}
{{- fail (printf "serviceAccount.annotations: %s gives a cloud role. A service gets its access from its claims instead" $key) }}
{{- end }}
{{- end }}

{{- /* Replicas */}}
{{- $min := int (include "workload.minReplicas" .) }}
{{- if and (lt $min 2) (not $v.availability.allowSingleReplica) }}
{{- if $v.autoscaling.enabled }}
{{- fail (printf "autoscaling.minReplicas must be >= 2 for high availability (got %d). Set availability.allowSingleReplica=true only for single-node targets" $min) }}
{{- else }}
{{- fail (printf "replicaCount must be >= 2 for high availability (got %d). Set availability.allowSingleReplica=true only for single-node targets" $min) }}
{{- end }}
{{- end }}
{{- if lt $min 1 }}
{{- fail (printf "replica count must be >= 1 (got %d)" $min) }}
{{- end }}
{{- if and $v.autoscaling.enabled (lt (int $v.autoscaling.maxReplicas) $min) }}
{{- fail (printf "autoscaling.maxReplicas (%d) must be >= autoscaling.minReplicas (%d)" (int $v.autoscaling.maxReplicas) $min) }}
{{- end }}
{{- if and $v.autoscaling.enabled (not $v.autoscaling.targetCPUUtilizationPercentage) (not $v.autoscaling.targetMemoryUtilizationPercentage) }}
{{- fail "autoscaling needs targetCPUUtilizationPercentage or targetMemoryUtilizationPercentage" }}
{{- end }}

{{- /* Resources */}}
{{- $req := dig "requests" dict ($v.resources | default dict) }}
{{- if not $req.cpu }}
{{- fail "resources.requests.cpu is required" }}
{{- end }}
{{- if not $req.memory }}
{{- fail "resources.requests.memory is required" }}
{{- end }}

{{- /* PDB: must allow at least one eviction */}}
{{- if include "workload.pdbEnabled" . }}
{{- $minAvail := $v.pdb.minAvailable | toString }}
{{- if and $v.pdb.minAvailable (ne $minAvail "") }}
{{- if hasSuffix "%" $minAvail }}
{{- if eq $minAvail "100%" }}
{{- fail "pdb.minAvailable 100% blocks every voluntary eviction (node drains hang)" }}
{{- end }}
{{- else if ge (int $minAvail) $min }}
{{- fail (printf "pdb.minAvailable (%s) must be lower than the minimum replica count (%d), or node drains hang" $minAvail $min) }}
{{- end }}
{{- else }}
{{- $maxUnavail := $v.pdb.maxUnavailable | toString }}
{{- if or (eq $maxUnavail "") (eq $maxUnavail "<nil>") (eq $maxUnavail "0") (eq $maxUnavail "0%") }}
{{- fail "pdb.maxUnavailable must be >= 1 (or a non-zero percentage) when pdb.minAvailable is not set" }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Graceful shutdown */}}
{{- if and (not $v.lifecycle.override) (ge (int $v.lifecycle.preStopSleepSeconds) (int $v.terminationGracePeriodSeconds)) }}
{{- fail (printf "terminationGracePeriodSeconds (%d) must be greater than lifecycle.preStopSleepSeconds (%d)" (int $v.terminationGracePeriodSeconds) (int $v.lifecycle.preStopSleepSeconds)) }}
{{- end }}

{{- /* Probes: at most one handler each */}}
{{- $keys := include "workload.probeHandlerKeys" . | fromJsonArray }}
{{- range $name := list "startup" "liveness" "readiness" }}
{{- $p := index $v.probes $name }}
{{- if $p.enabled }}
{{- $n := 0 }}
{{- range $keys }}{{- if index $p . }}{{- $n = add1 $n }}{{- end }}{{- end }}
{{- if gt $n 1 }}
{{- fail (printf "probes.%s has more than one handler (httpGet/tcpSocket/exec/grpc); null the default one, e.g. probes.%s.httpGet: null" $name $name) }}
{{- end }}
{{- if and (eq $n 0) (ne $name "startup") }}
{{- fail (printf "probes.%s is enabled but has no handler (httpGet/tcpSocket/exec/grpc)" $name) }}
{{- end }}
{{- end }}
{{- end }}
{{- if and $v.probes.startup.enabled (not $v.probes.liveness.enabled) }}
{{- $n := 0 }}
{{- range $keys }}{{- if index $v.probes.startup . }}{{- $n = add1 $n }}{{- end }}{{- end }}
{{- if eq $n 0 }}
{{- fail "probes.startup has no handler and probes.liveness is disabled, so there is nothing to reuse; set a startup handler or disable it" }}
{{- end }}
{{- end }}

{{- /* Writable paths: absolute, unique mount paths and volume names */}}
{{- $mounts := list }}
{{- $names := list }}
{{- range (include "workload.writablePaths" . | fromJsonArray) }}
{{- if not (hasPrefix "/" .) }}
{{- fail (printf "writablePaths entries must be absolute paths. Got: %s" .) }}
{{- end }}
{{- $mounts = append $mounts (trimSuffix "/" .) }}
{{- $names = append $names (include "workload.writableVolumeName" .) }}
{{- end }}
{{- range $v.extraVolumeMounts }}{{- $mounts = append $mounts (trimSuffix "/" .mountPath) }}{{- end }}
{{- range $v.extraVolumes }}{{- $names = append $names .name }}{{- end }}
{{- if ne (len $mounts) (len (uniq $mounts)) }}
{{- fail (printf "duplicate mount paths across writableTmp, writablePaths and extraVolumeMounts: %s" (join ", " $mounts)) }}
{{- end }}
{{- if ne (len $names) (len (uniq $names)) }}
{{- fail (printf "duplicate volume names across writablePaths and extraVolumes: %s" (join ", " $names)) }}
{{- end }}
{{- end }}
