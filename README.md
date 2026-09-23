# Istio Sidecar Policies Lab

A hands-on lab exploring **zero-trust authorization** in a Kubernetes service mesh using Istio, OPA, and Keycloak. The goal is to demystify how multiple security layers work together — and how to split responsibilities cleanly between infrastructure and application concerns.

## What this lab demystifies

### Layered authorization without coupling
Most teams either push all authorization logic into the application or rely solely on a gateway. This lab shows a third path: splitting responsibility across layers, each doing what it does best.

- **Istio `RequestAuthentication`** validates JWT signatures and issuer — cryptographic work the mesh does for free, no application code needed.
- **Istio `AuthorizationPolicy` (ALLOW)** enforces JWT presence at the mesh level — a request without a valid token never reaches the service.
- **OPA `AuthorizationPolicy` (CUSTOM)** enforces business rules — scopes (`tokenizer.write`) and realm roles (`maintainer`) extracted from the JWT payload.

The application itself has zero authorization code.

### Zero-trust by default
An ALLOW policy means the default stance is **deny everything**. Only explicitly listed paths and principals are permitted. Health endpoints are exempt without requiring a JWT — everything else needs one.

### mTLS for service-to-service trust
`PeerAuthentication` enforces mutual TLS in STRICT mode across all namespaces. The `bin-checker-service` goes further: it uses a `DENY` policy to reject requests from any principal that is not the `tokenization-service` service account — even inside the cluster.

### Centralized OPA as an ext_authz provider
A single OPA instance in the `opa` namespace serves as an external authorization provider for Istio via the Envoy `ext_authz` gRPC protocol. Policies are bundled and stored in MinIO; OPA polls for updates every 30–60 seconds. Policy lifecycle is owned by each service — `tokenization-service` ships its own `.rego` bundle alongside its Kubernetes manifests.

### Global rate limiting, keyed by client identity — not by pod
A `local_ratelimit` filter keeps its token bucket in each sidecar's own memory, so with N replicas the effective limit becomes N× the configured value, and every pod counts independently. This lab instead wires Envoy's **global rate limit** filter, backed by a shared [`envoyproxy/ratelimit`](https://github.com/envoyproxy/ratelimit) service and Redis, so the quota is enforced correctly across every replica of a service.

The key is client identity, not IP or pod: `RequestAuthentication.outputClaimToHeaders` promotes the already-verified `azp` claim (the Keycloak client_id) into an `x-client-id` header — no application code involved. An `EnvoyFilter` per app inserts the `ratelimit` HTTP filter right after `jwt_authn` (the only filter it depends on) and attaches a `rate_limits` route action that builds a descriptor from that header. A request over quota gets a `429` straight from the sidecar; the application container never sees it.

The `ratelimit` service is shared by both apps but multi-tenant by design: its config is one YAML file per app (`domain: tokenization_service`, `domain: bin_checker_service`), each with its own `client_id` descriptor and limit. Because both domains write to the same Redis, cross-service traffic is naturally isolated by domain name — verified in this lab by watching `tokenization-service`'s call to `bin-checker-service` (it forwards the original token) get counted under its *own* separate key, not the caller's.

---

## Architecture

```mermaid
flowchart TB
  Ingress["Istio Ingress"]

  subgraph TS["tokenization-service Pod"]
    direction LR
    subgraph TSSidecar["Istio Sidecar"]
      direction LR
      TS1["RequestAuthentication<br/>(JWT validation)"]
      TS2["AuthorizationPolicy ALLOW<br/>(JWT presence)"]
      TS3["AuthorizationPolicy CUSTOM<br/>(OPA)"]
      TS4["PeerAuthentication STRICT<br/>(mTLS)"]
    end
    TSApp["Application container<br/>(zero auth code)"]
  end

  subgraph BC["bin-checker-service Pod"]
    direction TB
    BCApp["Application container<br/>(zero auth code)"]
    subgraph BCSidecar["Istio Sidecar"]
      direction LR
      BC1["PeerAuthentication STRICT<br/>(mTLS)"]
      BC2["RequestAuthentication<br/>(JWT validation)"]
      BC3["AuthorizationPolicy DENY<br/>(principals)"]
      BC4["AuthorizationPolicy ALLOW<br/>(JWT presence)"]
    end
  end

  subgraph KeycloakPod["Keycloak"]
    Keycloak["Keycloak<br/>(identity)"]
  end

  subgraph OPAPod["OPA Pod"]
    direction LR
    OPA["OPA<br/>(ext_authz)"]
  end

  subgraph MinIOPod["MinIO Pod"]
    MinIO["MinIO<br/>(bundles)"]
  end

  Ingress --> TSSidecar
  TS1 --> TS2
  TS2 --> TS3
  TS3 -->|"Success"| TSApp
  TSApp -->|"Call Bin-Checker-Service (Egress)"| TS4
  TS4 -->|"mTLS (service account SPIFFE)"| BC1
  BC1 --> BC2
  BC2 --> BC3
  BC3 --> BC4
  TS1 -->|"Get JWKS"| Keycloak
  BC2 -->|"Get JWKS"| Keycloak
  BC4 --> BCApp
  TS3 -->|"ext_authz gRPC"| OPA
  MinIO --> OPA
```

### OPA authorization flow for `POST /v1/*`

```mermaid
flowchart LR
    A["Request"] --> B["Istio sidecar"]
    B --> C["OPA gRPC (ext_authz)"]
    C --> D{"tokenizer.write scope?<br/>maintainer realm role?"}
    D -->|yes| E["allow"]
    D -->|no| F["deny"]
```

### Global rate limit flow (per `client_id`, shared across replicas)

```mermaid
flowchart LR
    A["Request + JWT"] --> B["jwt_authn<br/>(verifies JWT, sets x-client-id from azp claim)"]
    B --> C["ratelimit filter<br/>(sidecar)"]
    C -->|"gRPC descriptor:<br/>domain + client_id"| D["ratelimit service"]
    D <-->|"INCR / TTL"| E["Redis<br/>(shared, per-domain keys)"]
    D -->|"OK"| F["request continues<br/>(RBAC / OPA / app)"]
    D -->|"OVER_LIMIT"| G["429<br/>(app never sees it)"]
```

---

## Prerequisites

| Tool | Purpose |
|---|---|
| [OrbStack](https://orbstack.dev) | Local Kubernetes cluster |
| [Docker](https://www.docker.com) | Build application images; run ephemeral OPA/mc containers |
| [istioctl](https://istio.io/latest/docs/setup/getting-started/) | Install and manage Istio |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | Interact with the cluster |
| GNU Make | Run lab targets |

No other tools need to be installed locally. OPA and MinIO CLI (`mc`) are invoked via ephemeral Docker containers.

---

## Getting started

### 1. Provision infrastructure

```bash
make infra
```

This runs in order: `kubernetes` → `istio` → `keycloak` → `minio` → `opa` → `redis` → `ratelimit`.

### 2. Publish OPA policies

```bash
make publish-policies
```

Runs OPA tests, builds the bundle, and uploads it to MinIO. OPA polls for the new bundle within 60 seconds.

### 3. Deploy applications

```bash
make deploy-bin-checker-service
make deploy-tokenization-service
```

### Tear down

```bash
make clean   # stops and resets the OrbStack cluster
```

---

## Makefile reference

| Target | Description |
|---|---|
| `make infra` | Full infrastructure provisioning |
| `make kubernetes` | Start OrbStack k8s and wait for nodes |
| `make istio` | Install Istio and register OPA as ext_authz provider |
| `make keycloak` | Deploy Keycloak and import the `dev` realm |
| `make minio` | Deploy MinIO and create the `opa-bundles` bucket |
| `make opa` | Deploy OPA |
| `make redis` | Deploy Redis (shared backend for global rate limiting) |
| `make ratelimit` | Deploy the `envoyproxy/ratelimit` service (depends on `redis`) |
| `make deploy-tokenization-service` | Build image and apply manifests |
| `make deploy-bin-checker-service` | Build image and apply manifests |
| `make build-policies` | Run OPA tests and build bundle |
| `make publish-policies` | Build bundle and upload to MinIO |
| `make clean` | Reset the cluster |

---

## Continuous integration

Each app has its own thin GitHub Actions workflow (`.github/workflows/<app>.yml`) that triggers on `push` to `main` when files under `apps/<app>/**` change. Both call a shared reusable workflow (`docker-build-push.yml`) that builds the image with Buildx and pushes it to `ghcr.io/wallanaq/<app>:latest`, using the repo's own `GITHUB_TOKEN` — no extra secrets required.

---

## Services & endpoints

| Service | URL |
|---|---|
| tokenization-service | http://tokenization-service.k8s.orb.local |
| bin-checker-service | http://bin-checker-service.k8s.orb.local |
| Keycloak | http://keycloak.k8s.orb.local |
| MinIO Console | http://minio.k8s.orb.local |
| MinIO API | http://minio-api.k8s.orb.local |
| Kiali | http://kiali.k8s.orb.local |
| Grafana | http://grafana.k8s.orb.local |
| Jaeger | http://jaeger.k8s.orb.local |
| Prometheus | http://prometheus.k8s.orb.local |

---

## Lab identity

**Realm:** `dev`  
**Client:** `rest-client` (confidential, `client_credentials` + `password` grant)

| User | Groups | Roles | Password |
|---|---|---|---|
| `john.doe` | Users, Maintainers | `viewer`, `maintainer` | `password` |
| `jane.doe` | Users | `viewer` | `password` |

Obtain a token (password grant):

```bash
curl -s -X POST http://keycloak.k8s.orb.local/realms/dev/protocol/openid-connect/token \
  -d "grant_type=password" \
  -d "client_id=rest-client" \
  -d "client_secret=ZoxeWS2LdJEtilfoTxLvJtOnhsnGIQQT" \
  -d "username=john.doe" \
  -d "password=John123" \
  -d "scope=openid tokenizer.write"
```

### Authorization matrix for `POST /v1/card/tokenize`

| Principal | Has JWT | `tokenizer.write` | `maintainer` role | Result |
|---|---|---|---|---|
| Anonymous | No | — | — | 403 |
| `jane.doe` | Yes | Yes | No | 403 |
| `john.doe` | Yes | Yes | Yes | 201 |
| `john.doe` | Yes | No | Yes | 403 |

---

## Technology stack

| Component | Technology | Version |
|---|---|---|
| Service mesh | Istio | 1.31.1 |
| External authorization | OPA (opa-envoy-plugin) | `latest-envoy-static` |
| Global rate limiting | envoyproxy/ratelimit | `master` |
| Rate limit backend | Redis | `7-alpine` |
| Identity provider | Keycloak | 26.2 |
| Bundle storage | MinIO | `latest` |
| Applications | Spring Boot | 4.1.0 |
| Runtime | Java | 25 |
| Local Kubernetes | OrbStack | — |

---

## Repository layout

```
.
├── Makefile
├── .github/workflows/                # CI: build & push each app's image to GHCR on change
├── .keycloak/
│   └── realm-export.json             # Dev realm (clients, scopes, roles, users)
├── apps/
│   ├── bin-checker-service/
│   │   ├── infra/kubernetes/         # Deployment, Service, AuthorizationPolicy, mTLS,
│   │   │                             # EnvoyFilter (rate limit)
│   │   └── http-client.rest
│   └── tokenization-service/
│       ├── infra/kubernetes/         # Deployment, Service, AuthorizationPolicy, mTLS,
│       │                             # EnvoyFilter (rate limit)
│       ├── policy/
│       │   ├── policy.rego           # OPA policy (scope + role enforcement)
│       │   └── .manifest
│       └── http-client.rest
└── infra/
    └── kubernetes/
        ├── istio/                    # IstioOperator (ext_authz registration), Gateway
        ├── keycloak/
        ├── minio/
        ├── observability/
        ├── opa/                      # OPA deployment, config (bundle polling, gRPC)
        ├── redis/                    # Shared Redis backend for rate limiting
        └── ratelimit/                # envoyproxy/ratelimit service (one domain per app)
```
