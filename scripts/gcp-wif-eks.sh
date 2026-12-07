#!/usr/bin/env bash
# Keyless auth: let KEDA on an EKS cluster read Google Cloud Monitoring
# (Pub/Sub backlog) with Workload Identity Federation. No Google key is created.
#
#   keda-operator pod --(EKS SA token, aud keda-gcp, 1 h)--> Google STS
#     --(verifies against the cluster's OIDC issuer)--> access token for
#     keda-metrics@PROJECT (roles/monitoring.viewer) --> Cloud Monitoring
#
# Run once per GCP project, then once per EKS cluster (each cluster has its own
# OIDC issuer, so it gets its own provider in the same pool). Idempotent.
#
# Usage:
#   PROJECT=my-gcp-project CLUSTER=dspm-dev-use2-eks REGION=us-east-2 \
#     scripts/gcp-wif-eks.sh
# Optional: POOL (eks-pool), PROVIDER (cluster name, max 32 chars),
#           GSA (keda-metrics), KSA (keda-operator), KSA_NAMESPACE (keda),
#           AUDIENCE (keda-gcp)
#
# Prints the credential config JSON: put it in the gcp-wif ConfigMap
# (argocd/apps/keda.yaml, extraObjects) and set CLOUDSDK_CORE_PROJECT there.
set -euo pipefail

: "${PROJECT:?set PROJECT (GCP project ID)}"
: "${CLUSTER:?set CLUSTER (EKS cluster name)}"
: "${REGION:?set REGION (EKS region)}"
POOL=${POOL:-eks-pool}
PROVIDER=${PROVIDER:-$(echo "${CLUSTER%-eks}" | cut -c1-32)}
GSA=${GSA:-keda-metrics}
KSA=${KSA:-keda-operator}
KSA_NAMESPACE=${KSA_NAMESPACE:-keda}
AUDIENCE=${AUDIENCE:-keda-gcp}

GSA_EMAIL="$GSA@$PROJECT.iam.gserviceaccount.com"
SUBJECT="system:serviceaccount:$KSA_NAMESPACE:$KSA"
PROJECT_NUM=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
ISSUER=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
  --query cluster.identity.oidc.issuer --output text)
echo "issuer:   $ISSUER" >&2
echo "subject:  $SUBJECT" >&2

gcloud services enable iam.googleapis.com iamcredentials.googleapis.com \
  sts.googleapis.com monitoring.googleapis.com --project "$PROJECT" >&2

# 1. Read-only Google service account (no key).
gcloud iam service-accounts describe "$GSA_EMAIL" --project "$PROJECT" >/dev/null 2>&1 ||
  gcloud iam service-accounts create "$GSA" --project "$PROJECT" \
    --display-name "KEDA metrics reader (keyless from EKS)" >&2
gcloud projects add-iam-policy-binding "$PROJECT" --condition=None \
  --member "serviceAccount:$GSA_EMAIL" --role roles/monitoring.viewer >/dev/null

# 2. Pool + one OIDC provider per EKS cluster. Only KEDA's SA may use it.
gcloud iam workload-identity-pools describe "$POOL" --project "$PROJECT" \
  --location global >/dev/null 2>&1 ||
  gcloud iam workload-identity-pools create "$POOL" --project "$PROJECT" \
    --location global --display-name "EKS clusters" >&2

provider_args=(
  --project "$PROJECT" --location global --workload-identity-pool "$POOL"
  --issuer-uri "$ISSUER"
  --allowed-audiences "$AUDIENCE"
  --attribute-mapping "google.subject=assertion.sub"
  --attribute-condition "assertion.sub=='$SUBJECT'"
)
if gcloud iam workload-identity-pools providers describe "$PROVIDER" --project "$PROJECT" \
     --location global --workload-identity-pool "$POOL" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc "$PROVIDER" "${provider_args[@]}" >&2
else
  gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" "${provider_args[@]}" >&2
fi

# 3. That EKS identity may act as the Google service account.
gcloud iam service-accounts add-iam-policy-binding "$GSA_EMAIL" --project "$PROJECT" \
  --role roles/iam.workloadIdentityUser \
  --member "principal://iam.googleapis.com/projects/$PROJECT_NUM/locations/global/workloadIdentityPools/$POOL/subject/$SUBJECT" \
  >/dev/null

# 4. Credential config (no secret inside) for the gcp-wif ConfigMap.
out=$(mktemp)
gcloud iam workload-identity-pools create-cred-config \
  "projects/$PROJECT_NUM/locations/global/workloadIdentityPools/$POOL/providers/$PROVIDER" \
  --service-account "$GSA_EMAIL" \
  --credential-source-file /var/run/secrets/gcp/token \
  --credential-source-type text \
  --output-file "$out" >&2
cat "$out"
rm -f "$out"
echo >&2
echo "Next: paste the JSON above into argocd/apps/keda.yaml (gcp-wif ConfigMap)," >&2
echo "set CLOUDSDK_CORE_PROJECT=$PROJECT there, sync, then use gcpPubsub.auth=podIdentity." >&2
