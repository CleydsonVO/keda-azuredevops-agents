# KEDA — Azure DevOps Self-Hosted Agents no AKS

> 🇺🇸 [Read in English](README.md)

Configuração completa do [KEDA](https://keda.sh) para provisionamento de agentes self-hosted do Azure DevOps em Kubernetes (AKS), com autenticação via **Workload Identity** e compartilhamento de workspace via **Azure Files** — sem segredos armazenados no cluster.

---

## Sumário

- [Como funciona](#como-funciona)
  - [ScaledJob vs ScaledObject](#scaledjob-vs-scaledobject)
  - [Ciclo de vida de um agente](#ciclo-de-vida-de-um-agente)
  - [Como o KEDA consulta o Azure DevOps](#como-o-keda-consulta-o-azure-devops)
  - [Workload Identity — cadeia de autenticação](#workload-identity--cadeia-de-autenticação)
  - [Token flow no start.sh](#token-flow-no-startsh)
- [Estrutura do projeto](#estrutura-do-projeto)
- [Imagem Docker](#imagem-docker)
- [Scaling com KEDA](#scaling-com-keda)
- [Azure Files](#azure-files)
- [Pré-requisitos](#pré-requisitos)
- [Deploy](#deploy)
- [Pipeline CI](#pipeline-ci)
- [Referências](#referências)

---

## Como funciona

### ScaledJob vs ScaledObject

O KEDA oferece dois recursos de scaling:

| Recurso | Escala | Ideal para |
|---|---|---|
| `ScaledObject` | Deployment / StatefulSet | Serviços que ficam sempre de pé (APIs, workers contínuos) |
| `ScaledJob` | Kubernetes Job | Tarefas pontuais que devem iniciar, executar e terminar |

Agentes do Azure DevOps são **cargas de trabalho pontuais**: cada agente processa exatamente um pipeline com a flag `--once` e encerra. O `ScaledJob` é o recurso correto porque ele cria um novo `Job` (e portanto um novo `Pod`) para cada unidade de trabalho na fila — sem reaproveitamento de estado entre execuções.

> Documentação oficial: [KEDA — ScaledJob](https://keda.sh/docs/latest/concepts/scaling-jobs/)

---

### Ciclo de vida de um agente

```
Azure DevOps
┌─────────────────────┐
│  Pool: SelfHosted   │
│  Fila: [P1][P2][P3] │  ← 3 pipelines enfileirados
└──────────┬──────────┘
           │ KEDA polling (a cada 30s)
           │ queueLength = 3
           ▼
┌─────────────────────┐
│   KEDA ScaledJob    │  cria 3 Jobs simultaneamente
│   (azure-pipelines  │  (respeitando maxReplicaCount)
│    scaler)          │
└──────────┬──────────┘
           │
     ┌─────┴──────┐──────────┐
     ▼            ▼          ▼
  Job/Pod 1    Job/Pod 2  Job/Pod 3
  processa P1  processa P2 processa P3
     │            │          │
     └────────────┴──────────┘
           todos terminam
           (status: Completed)
           │
           ▼
    KEDA verifica fila novamente
    queueLength = 0 → não cria novos Jobs
```

**Pontos-chave do ciclo:**
- O KEDA não gerencia pods diretamente — ele cria `Jobs` do Kubernetes, e o Job cria o Pod.
- Quando um Pod termina com sucesso, o Job é marcado como `Completed`. O KEDA mantém um histórico configurável (`successfulJobsHistoryLimit`).
- Se o Pod falha, o Job pode tentar novamente conforme `restartPolicy: OnFailure`.
- O parâmetro `targetPipelinesQueueLength: "1"` significa: *para cada 1 pipeline na fila, crie 1 agente*. Com 5 na fila e `maxReplicaCount: 10`, o KEDA cria 5 Jobs.

---

### Como o KEDA consulta o Azure DevOps

O scaler `azure-pipelines` do KEDA usa a [API REST do Azure DevOps](https://learn.microsoft.com/en-us/rest/api/azure/devops/distributedtask/agents/list) para verificar quantos jobs estão aguardando no pool:

```
GET https://dev.azure.com/{org}/_apis/distributedtask/pools/{poolId}/jobrequests
```

O KEDA faz essa chamada a cada `pollingInterval` segundos e calcula:

```
desiredReplicas = ceil(queueLength / targetPipelinesQueueLength)
```

A autenticação nessa chamada usa o `TriggerAuthentication`, que injeta o token da UAMI via Workload Identity — sem PAT ou senha armazenada.

> Documentação oficial: [KEDA Scaler — Azure Pipelines](https://keda.sh/docs/latest/scalers/azure-pipelines/)

---

### Workload Identity — cadeia de autenticação

O Workload Identity elimina a necessidade de secrets no cluster usando federação de identidade via OIDC:

```
AKS (OIDC Issuer)
│
│  emite ServiceAccount token assinado
│  montado em: $AZURE_FEDERATED_TOKEN_FILE
▼
Microsoft Entra ID
│
│  valida o token via OIDC federation
│  (issuer URL do AKS + subject = namespace/serviceaccount)
│  retorna access token da UAMI
▼
UAMI (User-Assigned Managed Identity)
│
├── acessa Azure DevOps API  (usado pelo KEDA no TriggerAuthentication)
├── autentica no pool de agentes  (usado pelo agente no start.sh)
└── monta Azure Files share  (usado pelo CSI Driver no PersistentVolume)
```

**Como o vínculo é criado:**

1. A UAMI é criada no Azure com um **Federated Credential** apontando para:
   - Issuer: URL do OIDC do cluster AKS
   - Subject: `system:serviceaccount:<namespace>:<serviceaccount-name>`

2. O `ServiceAccount` do Kubernetes recebe a anotação `azure.workload.identity/client-id` com o Client ID da UAMI.

3. O Pod usa a label `azure.workload.identity/use: "true"` — o webhook do Workload Identity injeta automaticamente as variáveis `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` e `AZURE_FEDERATED_TOKEN_FILE`.

> Documentação oficial: [AKS Workload Identity](https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview)

---

### Token flow no start.sh

O script `start.sh` implementa três formas de obter o token de acesso ao Azure DevOps, em ordem de prioridade:

```
start.sh
│
├─ AZURE_FEDERATED_TOKEN_FILE presente?
│   └─ SIM → az login --federated-token (Workload Identity)
│              az account get-access-token --resource 499b84ac-...
│              → AZP_TOKEN = Bearer token do Azure DevOps
│
├─ AZP_CLIENTID presente?
│   └─ SIM → az login --service-principal
│              az account get-access-token
│              → AZP_TOKEN = Bearer token
│
└─ Nenhum dos dois?
    └─ Usa AZP_TOKEN diretamente (PAT)
```

O resource ID `499b84ac-1321-427f-aa17-267ca6975798` é o identificador global da aplicação Azure DevOps no Microsoft Entra ID — o mesmo em todas as regiões e tenants. O token obtido é usado tanto para registrar o agente (`config.sh`) quanto para desregistrá-lo no `cleanup()` ao final do job.

---

## Estrutura do projeto

```
keda-azuredevops-agents/
├── azure-devops-agent-linux/
│   ├── Docker/
│   │   ├── Dockerfile                           # Imagem do agente (Ubuntu 24.04 + toolchain)
│   │   └── start.sh                             # Script de inicialização e autenticação
│   ├── azure-devops-config-linux.yaml           # ConfigMap com a URL da organização
│   ├── azure-devops-agent-scaler-job-linux.yaml # KEDA ScaledJob
│   ├── keda-azure-devops-auth-linux.yaml        # TriggerAuthentication (Workload Identity)
│   ├── serviceaccount-linux.yaml                # ServiceAccount com anotação UAMI
│   ├── roles.yaml                               # ClusterRoleBinding
│   ├── pv-agent-workspace.yaml                  # PersistentVolume (Azure Files)
│   └── pvc-agent-workspace.yaml                 # PersistentVolumeClaim
└── pipeline/
    └── azure-pipelines.yml                      # Pipeline CI (build/push + rollout opcional)
```

---

## Imagem Docker

**Base:** `ubuntu:24.04`

**Toolchain instalada:**

| Ferramenta | Uso |
|---|---|
| Azure CLI + extensão `azure-devops` | Interação com Azure e Azure DevOps API |
| .NET SDK 8 | Build de aplicações .NET |
| Node.js 20 LTS + npm | Build de projetos JavaScript/TypeScript |
| Docker CLI | Build e push de imagens dentro do pipeline |
| Terraform (latest) | Provisionamento de infraestrutura como código |
| Checkov | Análise estática de segurança em IaC (Terraform, ARM, K8s) |
| Ansible | Automação de configuração e provisionamento |
| Python 3 + requests, pytest, pylint | Scripts, testes e base para Checkov/Ansible |

### Build local

```bash
docker build -t azdevops-agent ./azure-devops-agent-linux/Docker/
```

---

## Scaling com KEDA

O `ScaledJob` monitora o comprimento da fila do pool `SelfHosted-Linux-Pool` e cria Jobs conforme a demanda.

**Parâmetros relevantes:**

```yaml
pollingInterval: 30                    # verifica a fila a cada 30 segundos
targetPipelinesQueueLength: "1"        # cria 1 agente por pipeline enfileirado
minReplicaCount: 1                     # mantém ao menos 1 agente disponível
maxReplicaCount: 10                    # limite de agentes simultâneos
successfulJobsHistoryLimit: 5          # Jobs concluídos mantidos para histórico
failedJobsHistoryLimit: 5              # Jobs falhos mantidos para diagnóstico
```

**Comportamento:**
- Fila com 0 jobs → KEDA não cria novos Jobs (com `minReplicaCount: 0`, nenhum pod roda)
- Fila com 3 jobs → KEDA cria 3 Jobs em paralelo
- Cada pod executa `--once`: processa 1 pipeline e termina, liberando recursos

### Variáveis de ambiente do agente

| Variável | Descrição |
|---|---|
| `AZP_URL` | URL da organização Azure DevOps (**obrigatório**) |
| `AZP_POOL` | Nome do pool de agentes |
| `AZP_AGENT_NAME` | Nome do agente (padrão: hostname do pod) |
| `AZP_WORK` | Diretório de trabalho do agente |
| `AZURE_CLIENT_ID` | Client ID da UAMI — injetado pelo webhook de Workload Identity |
| `AZURE_TENANT_ID` | Tenant ID — injetado pelo webhook de Workload Identity |
| `AZURE_FEDERATED_TOKEN_FILE` | Caminho do token OIDC — injetado pelo webhook de Workload Identity |
| `AZP_TOKEN` | PAT para autenticação direta (fallback) |

---

## Azure Files

O Azure Files share é montado em `/mnt/agent-workspace` em cada agente via CSI Driver. O driver autentica na Storage Account usando a UAMI — sem connection strings ou chaves de acesso no cluster.

| Parâmetro | Valor |
|---|---|
| Driver CSI | `file.csi.azure.com` |
| Capacidade | 50Gi |
| Acesso | ReadWriteMany |
| Autenticação | UAMI via `clientID` no `volumeAttributes` |

O `ReadWriteMany` permite que múltiplos agentes (Pods) montem o mesmo share simultaneamente, útil para compartilhar artefatos entre pipelines que rodam em paralelo.

> Documentação oficial: [Azure Files CSI Driver](https://learn.microsoft.com/en-us/azure/aks/azure-files-csi)

---

## Pré-requisitos

- Cluster AKS com **KEDA** instalado:
  ```bash
  helm repo add kedacore https://kedacore.github.io/charts
  helm install keda kedacore/keda --namespace keda --create-namespace
  ```
- **Workload Identity** e **OIDC Issuer** habilitados no cluster:
  ```bash
  az aks update --enable-workload-identity --enable-oidc-issuer \
    --resource-group <rg> --name <cluster>
  ```
- **CSI Driver para Azure Files** instalado (habilitado por padrão em clusters AKS recentes)
- UAMI criada e federada com o ServiceAccount do Kubernetes:
  ```bash
  az identity federated-credential create \
    --name fed-devops-agent \
    --identity-name <uami-name> \
    --resource-group <rg> \
    --issuer $(az aks show --query oidcIssuerProfile.issuerUrl -o tsv ...) \
    --subject "system:serviceaccount:devops-agents:devops-agent-sa"
  ```
- UAMI adicionada como membro do pool no Azure DevOps com permissão de leitura da fila
- Namespace criado: `kubectl create namespace devops-agents`

---

## Deploy

### 1. Preencha os placeholders

Substitua os valores antes de aplicar os manifests:

| Placeholder | Descrição |
|---|---|
| `<YOUR_ORG>` | Nome da organização no Azure DevOps |
| `<YOUR_ACR>` | Nome do Azure Container Registry (sem `.azurecr.io`) |
| `<YOUR_UAMI_CLIENT_ID>` | Client ID da User-Assigned Managed Identity |
| `<YOUR_STORAGE_ACCOUNT>` | Nome da Storage Account com o Azure Files share |
| `<YOUR_RESOURCE_GROUP>` | Resource Group da Storage Account |
| `<YOUR_SUBSCRIPTION_ID>` | ID da subscription Azure |
| `<YOUR_TENANT_ID>` | ID do tenant Azure AD |
| `<YOUR_AAD_USER>@<YOUR_DOMAIN>` | Usuário AAD para o ClusterRoleBinding |
| `<YOUR_SERVICE_CONNECTION>` | Service Connection do Azure DevOps |
| `<YOUR_VARIABLE_GROUP>` | Variable Group com variáveis de ambiente |

### 2. Aplicar manifestos

```bash
# Ordem recomendada: identidade → RBAC → config → KEDA auth → storage → ScaledJob
kubectl apply -f azure-devops-agent-linux/serviceaccount-linux.yaml
kubectl apply -f azure-devops-agent-linux/roles.yaml
kubectl apply -f azure-devops-agent-linux/azure-devops-config-linux.yaml
kubectl apply -f azure-devops-agent-linux/keda-azure-devops-auth-linux.yaml
kubectl apply -f azure-devops-agent-linux/pv-agent-workspace.yaml
kubectl apply -f azure-devops-agent-linux/pvc-agent-workspace.yaml
kubectl apply -f azure-devops-agent-linux/azure-devops-agent-scaler-job-linux.yaml
```

### 3. Verificar estado

```bash
# Verifica o ScaledJob e seu estado de scaling
kubectl get scaledjob -n devops-agents
kubectl describe scaledjob azdevops-scaledjob -n devops-agents

# Jobs e Pods criados pelo KEDA
kubectl get jobs,pods -n devops-agents

# Logs de um agente em execução
kubectl logs -n devops-agents <pod-name> -f

# Eventos do namespace (útil para diagnosticar falhas)
kubectl get events -n devops-agents --sort-by=.lastTimestamp
```

---

## Pipeline CI

O `pipeline/azure-pipelines.yml` faz **build e push** da imagem para o ACR usando `$(Build.BuildId)` como tag, garantindo rastreabilidade entre builds e deploys.

**Parâmetro `rolloutAgents`:**
- `false` (padrão): apenas build e push da nova imagem
- `true`: após o push, deleta os Jobs/Pods dos agentes existentes (exceto o que está executando este pipeline). O KEDA detecta a fila ainda ativa e recria os agentes com a nova imagem em até 30s. O agente atual encerra naturalmente ao final do job.

### Variáveis esperadas no Variable Group

| Variável | Descrição |
|---|---|
| `CONTAINER_REGISTRY_NAME` | Nome do ACR (sem `.azurecr.io`) |
| `AKS_RESOURCE_GROUP` | Resource Group do cluster AKS |
| `AKS_CLUSTER_NAME` | Nome do cluster AKS |
| `AKS_NAMESPACE_LINUX` | Namespace dos agentes (`devops-agents`) |

---

## Referências

| Recurso | Link |
|---|---|
| KEDA — Conceitos gerais | https://keda.sh/docs/latest/concepts/ |
| KEDA — ScaledJob | https://keda.sh/docs/latest/concepts/scaling-jobs/ |
| KEDA — Scaler Azure Pipelines | https://keda.sh/docs/latest/scalers/azure-pipelines/ |
| KEDA — TriggerAuthentication | https://keda.sh/docs/latest/concepts/authentication/ |
| AKS — Workload Identity | https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview |
| AKS — Azure Files CSI Driver | https://learn.microsoft.com/en-us/azure/aks/azure-files-csi |
| Azure DevOps — Self-hosted agents | https://learn.microsoft.com/en-us/azure/devops/pipelines/agents/linux-agent |
| Azure DevOps — Agent pools REST API | https://learn.microsoft.com/en-us/rest/api/azure/devops/distributedtask/pools |
| Microsoft Entra — Workload Identity Federation | https://learn.microsoft.com/en-us/entra/workload-id/workload-identity-federation |

---

## Licença

MIT
