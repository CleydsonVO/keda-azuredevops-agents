# KEDA — Azure DevOps Self-Hosted Agents on AKS

> 🇧🇷 [Leia em Português](README.pt-BR.md)

Complete setup for running Azure DevOps self-hosted agents as Kubernetes Jobs on AKS, scaled on demand by [KEDA](https://keda.sh), authenticated via **Workload Identity** and sharing a workspace through **Azure Files** — no secrets stored in the cluster.

---

## Table of Contents

- [How it works](#how-it-works)
  - [ScaledJob vs ScaledObject](#scaledjob-vs-scaledobject)
  - [Agent lifecycle](#agent-lifecycle)
  - [How KEDA queries Azure DevOps](#how-keda-queries-azure-devops)
  - [Workload Identity — authentication chain](#workload-identity--authentication-chain)
  - [Token flow in start.sh](#token-flow-in-startsh)
- [Project structure](#project-structure)
- [Docker image](#docker-image)
- [Scaling with KEDA](#scaling-with-keda)
- [Azure Files](#azure-files)
- [Prerequisites](#prerequisites)
- [Deploy](#deploy)
- [CI Pipeline](#ci-pipeline)
- [References](#references)

---

## How it works

### ScaledJob vs ScaledObject

KEDA provides two scaling resources:

| Resource | Scales | Best for |
|---|---|---|
| `ScaledObject` | Deployment / StatefulSet | Long-running services (APIs, continuous workers) |
| `ScaledJob` | Kubernetes Job | Short-lived tasks that start, run and terminate |

Azure DevOps agents are **ephemeral workloads**: each agent processes exactly one pipeline with the `--once` flag and exits. `ScaledJob` is the right choice because it creates a new `Job` (and therefore a new `Pod`) for each work item in the queue — no state is shared between runs.

> Official docs: [KEDA — ScaledJob](https://keda.sh/docs/latest/concepts/scaling-jobs/)

---

### Agent lifecycle

```
Azure DevOps
┌─────────────────────┐
│  Pool: SelfHosted   │
│  Queue: [P1][P2][P3]│  ← 3 pipelines queued
└──────────┬──────────┘
           │ KEDA polling (every 30s)
           │ queueLength = 3
           ▼
┌─────────────────────┐
│   KEDA ScaledJob    │  creates 3 Jobs simultaneously
│   (azure-pipelines  │  (capped by maxReplicaCount)
│    scaler)          │
└──────────┬──────────┘
           │
     ┌─────┴──────┐──────────┐
     ▼            ▼          ▼
  Job/Pod 1    Job/Pod 2  Job/Pod 3
  runs P1      runs P2    runs P3
     │            │          │
     └────────────┴──────────┘
           all complete
           (status: Completed)
           │
           ▼
    KEDA polls again
    queueLength = 0 → no new Jobs created
```

**Key points:**
- KEDA does not manage pods directly — it creates Kubernetes `Jobs`, which in turn create Pods.
- When a Pod completes successfully, its Job is marked `Completed`. KEDA keeps a configurable history (`successfulJobsHistoryLimit`).
- If a Pod fails, the Job may retry according to `restartPolicy: OnFailure`.
- `targetPipelinesQueueLength: "1"` means: *create 1 agent per pipeline in the queue*. With 5 queued and `maxReplicaCount: 10`, KEDA creates 5 Jobs.

---

### How KEDA queries Azure DevOps

The `azure-pipelines` scaler calls the [Azure DevOps REST API](https://learn.microsoft.com/en-us/rest/api/azure/devops/distributedtask/agents/list) to check how many jobs are waiting in the pool:

```
GET https://dev.azure.com/{org}/_apis/distributedtask/pools/{poolId}/jobrequests
```

KEDA makes this call every `pollingInterval` seconds and computes:

```
desiredReplicas = ceil(queueLength / targetPipelinesQueueLength)
```

Authentication for this call uses the `TriggerAuthentication`, which provides a UAMI token via Workload Identity — no PAT or password stored in the cluster.

> Official docs: [KEDA Scaler — Azure Pipelines](https://keda.sh/docs/latest/scalers/azure-pipelines/)

---

### Workload Identity — authentication chain

Workload Identity eliminates the need for secrets in the cluster by using OIDC identity federation:

```
AKS (OIDC Issuer)
│
│  issues a signed ServiceAccount token
│  mounted at: $AZURE_FEDERATED_TOKEN_FILE
▼
Microsoft Entra ID
│
│  validates the token via OIDC federation
│  (AKS issuer URL + subject = namespace/serviceaccount)
│  returns an access token for the UAMI
▼
UAMI (User-Assigned Managed Identity)
│
├── accesses Azure DevOps API        (used by KEDA via TriggerAuthentication)
├── authenticates the agent pool     (used by the agent in start.sh)
└── mounts Azure Files share         (used by the CSI Driver in the PersistentVolume)
```

**How the binding is created:**

1. The UAMI is created in Azure with a **Federated Credential** pointing to:
   - Issuer: OIDC URL of the AKS cluster
   - Subject: `system:serviceaccount:<namespace>:<serviceaccount-name>`

2. The Kubernetes `ServiceAccount` gets the annotation `azure.workload.identity/client-id` with the UAMI's Client ID.

3. The Pod uses the label `azure.workload.identity/use: "true"` — the Workload Identity webhook automatically injects `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_FEDERATED_TOKEN_FILE`.

> Official docs: [AKS Workload Identity](https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview)

---

### Token flow in start.sh

The `start.sh` script implements three ways to obtain an Azure DevOps access token, in priority order:

```
start.sh
│
├─ AZURE_FEDERATED_TOKEN_FILE present?
│   └─ YES → az login --federated-token  (Workload Identity)
│              az account get-access-token --resource 499b84ac-...
│              → AZP_TOKEN = Azure DevOps Bearer token
│
├─ AZP_CLIENTID present?
│   └─ YES → az login --service-principal
│              az account get-access-token
│              → AZP_TOKEN = Bearer token
│
└─ Neither?
    └─ Uses AZP_TOKEN directly (PAT)
```

The resource ID `499b84ac-1321-427f-aa17-267ca6975798` is the global identifier for the Azure DevOps application in Microsoft Entra ID — the same across all regions and tenants. The token obtained is used both to register the agent (`config.sh`) and to deregister it in `cleanup()` at the end of the job.

---

## Project structure

```
keda-azuredevops-agents/
├── azure-devops-agent-linux/
│   ├── Docker/
│   │   ├── Dockerfile                           # Agent image (Ubuntu 24.04 + toolchain)
│   │   └── start.sh                             # Startup and authentication script
│   ├── azure-devops-config-linux.yaml           # ConfigMap with the organization URL
│   ├── azure-devops-agent-scaler-job-linux.yaml # KEDA ScaledJob
│   ├── keda-azure-devops-auth-linux.yaml        # TriggerAuthentication (Workload Identity)
│   ├── serviceaccount-linux.yaml                # ServiceAccount with UAMI annotation
│   ├── roles.yaml                               # ClusterRoleBinding
│   ├── pv-agent-workspace.yaml                  # PersistentVolume (Azure Files)
│   └── pvc-agent-workspace.yaml                 # PersistentVolumeClaim
└── pipeline/
    └── azure-pipelines.yml                      # CI pipeline (build/push + optional rollout)
```

---

## Docker image

**Base:** `ubuntu:24.04`

**Installed toolchain:**

| Tool | Purpose |
|---|---|
| Azure CLI + `azure-devops` extension | Azure and Azure DevOps API interaction |
| .NET SDK 8 | Build .NET applications |
| Node.js 20 LTS + npm | Build JavaScript/TypeScript projects |
| Docker CLI | Build and push container images inside pipelines |
| Terraform (latest) | Infrastructure as Code provisioning |
| Checkov | Static security analysis for IaC (Terraform, ARM, K8s) |
| Ansible | Configuration management and provisioning automation |
| Python 3 + requests, pytest, pylint | Scripts, tests and base runtime for Checkov/Ansible |

### Local build

```bash
docker build -t azdevops-agent ./azure-devops-agent-linux/Docker/
```

---

## Scaling with KEDA

The `ScaledJob` monitors the queue length of the `SelfHosted-Linux-Pool` pool and creates Jobs on demand.

**Key parameters:**

```yaml
pollingInterval: 30                    # checks the queue every 30 seconds
targetPipelinesQueueLength: "1"        # creates 1 agent per queued pipeline
minReplicaCount: 1                     # keeps at least 1 agent available
maxReplicaCount: 10                    # maximum number of concurrent agents
successfulJobsHistoryLimit: 5          # completed Jobs retained for history
failedJobsHistoryLimit: 5              # failed Jobs retained for diagnostics
```

**Behavior:**
- Queue with 0 jobs → KEDA creates no new Jobs (with `minReplicaCount: 0`, no pods run at all)
- Queue with 3 jobs → KEDA creates 3 Jobs in parallel
- Each pod runs `--once`: processes 1 pipeline and terminates, freeing resources

### Agent environment variables

| Variable | Description |
|---|---|
| `AZP_URL` | Azure DevOps organization URL (**required**) |
| `AZP_POOL` | Agent pool name |
| `AZP_AGENT_NAME` | Agent name (defaults to pod hostname) |
| `AZP_WORK` | Agent working directory |
| `AZURE_CLIENT_ID` | UAMI Client ID — injected by the Workload Identity webhook |
| `AZURE_TENANT_ID` | Tenant ID — injected by the Workload Identity webhook |
| `AZURE_FEDERATED_TOKEN_FILE` | OIDC token path — injected by the Workload Identity webhook |
| `AZP_TOKEN` | PAT for direct authentication (fallback) |

---

## Azure Files

The Azure Files share is mounted at `/mnt/agent-workspace` in each agent via the CSI Driver. The driver authenticates to the Storage Account using the UAMI — no connection strings or access keys in the cluster.

| Parameter | Value |
|---|---|
| CSI Driver | `file.csi.azure.com` |
| Capacity | 50Gi |
| Access mode | ReadWriteMany |
| Authentication | UAMI via `clientID` in `volumeAttributes` |

`ReadWriteMany` allows multiple agents (Pods) to mount the same share simultaneously, useful for sharing artifacts between pipelines running in parallel.

> Official docs: [Azure Files CSI Driver](https://learn.microsoft.com/en-us/azure/aks/azure-files-csi)

---

## Prerequisites

- AKS cluster with **KEDA** installed:
  ```bash
  helm repo add kedacore https://kedacore.github.io/charts
  helm install keda kedacore/keda --namespace keda --create-namespace
  ```
- **Workload Identity** and **OIDC Issuer** enabled on the cluster:
  ```bash
  az aks update --enable-workload-identity --enable-oidc-issuer \
    --resource-group <rg> --name <cluster>
  ```
- **Azure Files CSI Driver** installed (enabled by default on recent AKS clusters)
- UAMI created and federated with the Kubernetes ServiceAccount:
  ```bash
  az identity federated-credential create \
    --name fed-devops-agent \
    --identity-name <uami-name> \
    --resource-group <rg> \
    --issuer $(az aks show --query oidcIssuerProfile.issuerUrl -o tsv ...) \
    --subject "system:serviceaccount:devops-agents:devops-agent-sa"
  ```
- UAMI added as a member of the Azure DevOps agent pool with queue read permission
- Namespace created: `kubectl create namespace devops-agents`

---

## Deploy

### 1. Fill in the placeholders

Replace all placeholder values before applying the manifests:

| Placeholder | Description |
|---|---|
| `<YOUR_ORG>` | Azure DevOps organization name |
| `<YOUR_ACR>` | Azure Container Registry name (without `.azurecr.io`) |
| `<YOUR_UAMI_CLIENT_ID>` | User-Assigned Managed Identity Client ID |
| `<YOUR_STORAGE_ACCOUNT>` | Storage Account name hosting the Azure Files share |
| `<YOUR_RESOURCE_GROUP>` | Storage Account resource group |
| `<YOUR_SUBSCRIPTION_ID>` | Azure subscription ID |
| `<YOUR_TENANT_ID>` | Azure AD tenant ID |
| `<YOUR_AAD_USER>@<YOUR_DOMAIN>` | AAD user for the ClusterRoleBinding |
| `<YOUR_SERVICE_CONNECTION>` | Azure DevOps service connection name |
| `<YOUR_VARIABLE_GROUP>` | Azure DevOps variable group name |

### 2. Apply manifests

```bash
# Recommended order: identity → RBAC → config → KEDA auth → storage → ScaledJob
kubectl apply -f azure-devops-agent-linux/serviceaccount-linux.yaml
kubectl apply -f azure-devops-agent-linux/roles.yaml
kubectl apply -f azure-devops-agent-linux/azure-devops-config-linux.yaml
kubectl apply -f azure-devops-agent-linux/keda-azure-devops-auth-linux.yaml
kubectl apply -f azure-devops-agent-linux/pv-agent-workspace.yaml
kubectl apply -f azure-devops-agent-linux/pvc-agent-workspace.yaml
kubectl apply -f azure-devops-agent-linux/azure-devops-agent-scaler-job-linux.yaml
```

### 3. Verify state

```bash
# Check the ScaledJob and its scaling status
kubectl get scaledjob -n devops-agents
kubectl describe scaledjob azdevops-scaledjob -n devops-agents

# Jobs and Pods created by KEDA
kubectl get jobs,pods -n devops-agents

# Logs from a running agent
kubectl logs -n devops-agents <pod-name> -f

# Namespace events (useful for diagnosing failures)
kubectl get events -n devops-agents --sort-by=.lastTimestamp
```

---

## CI Pipeline

The `pipeline/azure-pipelines.yml` **builds and pushes** the image to ACR using `$(Build.BuildId)` as the tag, ensuring traceability between builds and deployments.

**`rolloutAgents` parameter:**
- `false` (default): build and push only
- `true`: after the push, deletes existing agent Jobs/Pods (except the one running this pipeline). KEDA detects the active queue and recreates the agents with the new image within 30s. The current agent exits naturally at the end of the job.

### Expected Variable Group variables

| Variable | Description |
|---|---|
| `CONTAINER_REGISTRY_NAME` | ACR name (without `.azurecr.io`) |
| `AKS_RESOURCE_GROUP` | AKS cluster resource group |
| `AKS_CLUSTER_NAME` | AKS cluster name |
| `AKS_NAMESPACE_LINUX` | Agent namespace (`devops-agents`) |

---

## References

| Resource | Link |
|---|---|
| KEDA — General concepts | https://keda.sh/docs/latest/concepts/ |
| KEDA — ScaledJob | https://keda.sh/docs/latest/concepts/scaling-jobs/ |
| KEDA — Azure Pipelines scaler | https://keda.sh/docs/latest/scalers/azure-pipelines/ |
| KEDA — TriggerAuthentication | https://keda.sh/docs/latest/concepts/authentication/ |
| AKS — Workload Identity | https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview |
| AKS — Azure Files CSI Driver | https://learn.microsoft.com/en-us/azure/aks/azure-files-csi |
| Azure DevOps — Self-hosted agents | https://learn.microsoft.com/en-us/azure/devops/pipelines/agents/linux-agent |
| Azure DevOps — Agent pools REST API | https://learn.microsoft.com/en-us/rest/api/azure/devops/distributedtask/pools |
| Microsoft Entra — Workload Identity Federation | https://learn.microsoft.com/en-us/entra/workload-id/workload-identity-federation |

---

## License

MIT
