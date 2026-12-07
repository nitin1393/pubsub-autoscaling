# Keyless scaling: 10 EKS namespaces on 10 GCP projects

**Goal:** each EKS namespace scales its workers on the Pub/Sub backlog of its
own GCP project. No service account keys anywhere.

## Design

```mermaid
flowchart LR
  subgraph EKS["EKS cluster"]
    direction TB
    KEDA["keda-operator<br/>(Prometheus scaler)"]
    AUTH["ClusterTriggerAuthentication<br/>gcp-keyless<br/>podIdentity: gcp"]
    KYV["Kyverno ClusterPolicy<br/>ns may only use its own project"]
    subgraph NS["namespaces"]
      N1["ns-1 · ScaledObject<br/>project-1 / sub-1"]
      N2["ns-2 · ScaledObject<br/>project-2 / sub-2"]
      N10["ns-10 · ScaledObject<br/>project-10 / sub-10"]
    end
    N1 & N2 & N10 --> AUTH --> KEDA
    KYV -. checks on apply .-> NS
  end

  subgraph GCP["Google Cloud"]
    direction TB
    STS["Google STS<br/>trusts EKS OIDC issuer"]
    SA["keda-metrics@platform-keda<br/>(1 service account)"]
    P1["project-1<br/>Cloud Monitoring"]
    P2["project-2<br/>Cloud Monitoring"]
    P10["project-10<br/>Cloud Monitoring"]
  end

  KEDA -- "1. EKS token (1 h)" --> STS
  STS -- "2. short-lived Google token" --> SA
  KEDA -- "3. PromQL: backlog, age" --> P1 & P2 & P10
  SA -. "monitoring.viewer on each" .-> P1 & P2 & P10
```

| Piece | Where | How many | Job |
|---|---|---|---|
| `platform-keda` project | GCP | 1 | Holds the identity pool, EKS provider and `keda-metrics@`. Lien against deletion. |
| `keda-metrics@platform-keda` | GCP | 1 | Read-only identity. `roles/monitoring.viewer` on each of the 10 projects. |
| Workload Identity pool + provider | GCP | 1 pool, 1 provider per EKS cluster | Trusts the cluster's OIDC issuer, only for `system:serviceaccount:keda:keda-operator`. |
| KEDA Helm values | EKS | 1 | Projected token (audience `keda-gcp`) + credential config, `GOOGLE_APPLICATION_CREDENTIALS`, `CLOUDSDK_CORE_PROJECT` (`argocd/apps/keda.yaml`). |
| `ClusterTriggerAuthentication gcp-keyless` | EKS | 1 | "Sign in as the operator's Google identity." Shared by all namespaces. |
| `ScaledObject` | EKS | 1 per namespace | Names its own project + subscription. |
| Kyverno `ClusterPolicy` | EKS | 1 | Namespace label `gcp-project` must match the project in `serverAddress`. |

**Why this design:** KEDA is the standard queue autoscaler; Workload
Identity Federation is Google's recommended auth from outside GCP; the
Prometheus scaler on Cloud Monitoring is KEDA's recommended replacement for the
deprecated `gcp-pubsub` scaler and accepts `podIdentity: gcp`.

## Request flow (every 15 s per namespace)

1. `keda-operator` reads its EKS service-account token (audience `keda-gcp`, rotated hourly).
2. Google STS checks it against the EKS OIDC issuer, then IAM Credentials issues a 1-hour token for `keda-metrics@platform-keda`.
3. KEDA sends the namespace's PromQL query to `https://monitoring.googleapis.com/v1/projects/<project-N>/location/global/prometheus`.
4. `project-N` checks its own IAM policy (`keda-metrics@` is `monitoring.viewer`) and returns the backlog.
5. KEDA feeds the number to the namespace's HPA, which sets the replicas.

## Setup

### 1. GCP (once)
```bash
gcloud projects create platform-keda --organization=<ORG_ID>
gcloud alpha resource-manager liens create --project=platform-keda \
  --restrictions=resourcemanager.projects.delete --reason="KEDA keyless auth for EKS"

# pool, EKS provider, keda-metrics@, workloadIdentityUser; prints the credential config
PROJECT=platform-keda CLUSTER=dspm-dev-use2-eks REGION=us-east-2 \
  scripts/gcp-wif-eks.sh > credential-config.json

# read-only metrics on the 10 projects
SA=keda-metrics@platform-keda.iam.gserviceaccount.com
for P in project-1 project-2 project-3 project-4 project-5 project-6 project-7 project-8 project-9 project-10; do
  gcloud projects add-iam-policy-binding "$P" --condition=None \
    --member "serviceAccount:$SA" --role roles/monitoring.viewer
done
```

### 2. KEDA (once)
Paste `credential-config.json` into the `gcp-wif` ConfigMap in
`argocd/apps/keda.yaml`, set `CLOUDSDK_CORE_PROJECT=platform-keda`, sync.

```yaml
apiVersion: keda.sh/v1alpha1
kind: ClusterTriggerAuthentication
metadata:
  name: gcp-keyless
spec:
  podIdentity:
    provider: gcp
```

### 3. Each namespace (repeat for ns-1 … ns-10)
```bash
kubectl label ns ns-1 gcp-project=project-1
```
```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: {name: worker-scaler, namespace: ns-1}
spec:
  scaleTargetRef: {name: my-worker}
  minReplicaCount: 0
  maxReplicaCount: 25
  pollingInterval: 15
  fallback: {failureThreshold: 3, replicas: 10}
  triggers:
    - type: prometheus
      name: backlog
      authenticationRef: {name: gcp-keyless, kind: ClusterTriggerAuthentication}
      metadata:
        serverAddress: https://monitoring.googleapis.com/v1/projects/project-1/location/global/prometheus
        query: max(max_over_time({"__name__"="pubsub.googleapis.com/subscription/num_undelivered_messages","monitored_resource"="pubsub_subscription","subscription_id"="sub-1"}[2m]))
        threshold: "20"   # waiting messages per pod
    - type: prometheus
      name: oldest-age
      authenticationRef: {name: gcp-keyless, kind: ClusterTriggerAuthentication}
      metadata:
        serverAddress: https://monitoring.googleapis.com/v1/projects/project-1/location/global/prometheus
        query: max(max_over_time({"__name__"="pubsub.googleapis.com/subscription/oldest_unacked_message_age","monitored_resource"="pubsub_subscription","subscription_id"="sub-1"}[2m]))
        threshold: "60"   # seconds of oldest message age per pod
```
Only the project and `subscription_id` change between namespaces.

### 4. Guardrail (once)
```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata: {name: scaledobject-own-gcp-project}
spec:
  validationFailureAction: Enforce
  rules:
    - name: own-project-only
      match:
        any:
          - resources: {kinds: [keda.sh/v1alpha1/ScaledObject]}
      context:
        - name: nsProject
          apiCall:
            urlPath: "/api/v1/namespaces/{{request.namespace}}"
            jmesPath: "metadata.labels.\"gcp-project\""
      validate:
        message: "This namespace may only scale on GCP project {{nsProject}}."
        foreach:
          - list: "request.object.spec.triggers[?type=='prometheus']"
            deny:
              conditions:
                any:
                  - key: "{{ contains(element.metadata.serverAddress, '/projects/{{nsProject}}/') }}"
                    operator: Equals
                    value: false
```

## Check
```bash
kubectl get scaledobject -A                     # READY=True everywhere
kubectl -n keda logs deploy/keda-operator | grep -i -E "gcp|google|sts|prometheus" | tail
```

## Failure modes
| What breaks | Effect | Fix |
|---|---|---|
| Token exchange fails (wrong audience, project number, SA name) | Triggers error; after 3 polls each namespace holds at `fallback.replicas` (10) | Fix the ConfigMap / provider; recovers on the next poll |
| Grant missing on one project | Only that namespace errors | Add `monitoring.viewer` on that project |
| `platform-keda` deleted | All namespaces fall back to 10 replicas | Lien prevents it; `gcloud projects undelete` within 30 days |
| Pub/Sub metrics delay | Google publishes backlog ~1–2 min late | Add a worker "in-flight" custom metric as a faster trigger |

## Adding project 11
One `monitoring.viewer` grant, one namespace label, one ScaledObject. Nothing
changes in KEDA or in Google's identity setup.
