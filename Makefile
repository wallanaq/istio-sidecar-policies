# ─────────────────────────────────────────────────────────────────────────────
# Infrastructure
# Provisions the Kubernetes cluster and installs all platform components.
# Usage: make infra
# ─────────────────────────────────────────────────────────────────────────────
ISTIO_VERSION := $(shell istioctl version 2>/dev/null | awk '/client version/{print $$NF; exit}')
ISTIO_ADDONS  := https://raw.githubusercontent.com/istio/istio/$(ISTIO_VERSION)/samples/addons
REGISTRY      := ghcr.io/wallanaq

# Floci accepts any non-empty credentials; OPA signs its bundle requests with the same values
# (see infra/kubernetes/opa/deployment.yaml).
AWS_CLI_IMAGE := amazon/aws-cli:latest
S3_ACCESS_KEY := test
S3_SECRET_KEY := test
S3_REGION     := us-east-1

.PHONY: infra kubernetes istio keycloak observability floci opa redis ratelimit clean

kubernetes:
	@echo "==> [1/3] Starting the Kubernetes cluster managed by OrbStack..."
	orbctl start k8s
	@echo "==> [2/3] Waiting until the Kubernetes API server is reachable and nodes are registered..."
	until kubectl get nodes > /dev/null 2>&1 && [ -n "$$(kubectl get nodes --no-headers 2>/dev/null)" ]; do sleep 2; done
	@echo "==> [3/3] Waiting for all registered nodes to reach Ready state..."
	kubectl wait --for=condition=Ready nodes --all --timeout=120s

istio:
	@echo "==> [1/3] Creating istio-system namespace..."
	kubectl create namespace istio-system --dry-run=client -o yaml | kubectl apply -f -
	@echo "==> [2/3] Installing Istio with default profile via IstioOperator..."
	istioctl install -f infra/kubernetes/istio/operator.yaml -y
	@echo "==> [3/3] Applying Gateway manifest..."
	kubectl apply -k infra/kubernetes/istio

keycloak:
	@echo "==> [1/4] Ensuring keycloak namespace exists..."
	kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f -
	@echo "==> [2/4] Creating realm ConfigMap from infra/keycloak/realm-export.json..."
	kubectl create configmap keycloak-realm -n keycloak \
		--from-file=realm-export.json=.keycloak/realm-export.json \
		--dry-run=client -o yaml | kubectl apply -f -
	@echo "==> [3/4] Applying Keycloak manifests..."
	kubectl apply -k infra/kubernetes/keycloak
	@echo "==> [4/4] Waiting for Keycloak to be ready..."
	kubectl rollout status deployment/keycloak -n keycloak --timeout=180s
	@echo ""
	@echo "    Console → http://keycloak.k8s.orb.local (admin / admin)"

observability:
	@echo "==> Detected Istio version: $(ISTIO_VERSION)"
	@echo "==> [1/3] Installing Prometheus, Grafana, Jaeger and Kiali addons..."
	kubectl apply -f $(ISTIO_ADDONS)/prometheus.yaml
	kubectl apply -f $(ISTIO_ADDONS)/grafana.yaml
	kubectl apply -f $(ISTIO_ADDONS)/jaeger.yaml
	kubectl apply -f $(ISTIO_ADDONS)/kiali.yaml
	@echo "==> [2/3] Waiting for observability stack to be ready..."
	kubectl rollout status deployment/prometheus -n istio-system --timeout=180s
	kubectl rollout status deployment/grafana    -n istio-system --timeout=180s
	kubectl rollout status deployment/jaeger     -n istio-system --timeout=180s
	kubectl rollout status deployment/kiali      -n istio-system --timeout=180s
	@echo "==> [3/3] Exposing dashboards via VirtualServices..."
	kubectl apply -k infra/kubernetes/observability
	@echo ""
	@echo "    Kiali      → http://kiali.k8s.orb.local"
	@echo "    Grafana    → http://grafana.k8s.orb.local"
	@echo "    Prometheus → http://prometheus.k8s.orb.local"
	@echo "    Jaeger     → http://jaeger.k8s.orb.local"

floci:
	@echo "==> [1/3] Applying Floci (S3 emulator) manifests..."
	kubectl apply -k infra/kubernetes/floci
	@echo "==> [2/3] Waiting for Floci to be ready..."
	kubectl rollout status deployment/floci -n floci --timeout=120s
	@echo "==> [3/3] Creating opa-bundles bucket..."
	kubectl run floci-setup \
		--image=$(AWS_CLI_IMAGE) \
		--namespace=floci \
		--rm --attach --restart=Never \
		--env=AWS_ACCESS_KEY_ID=$(S3_ACCESS_KEY) --env=AWS_SECRET_ACCESS_KEY=$(S3_SECRET_KEY) --env=AWS_DEFAULT_REGION=$(S3_REGION) \
		--overrides='{"metadata":{"annotations":{"sidecar.istio.io/inject":"false"}}}' \
		--command -- sh -c 'aws --endpoint-url http://floci.floci.svc.cluster.local:4566 s3api head-bucket --bucket opa-bundles 2>/dev/null || aws --endpoint-url http://floci.floci.svc.cluster.local:4566 s3 mb s3://opa-bundles'
	@echo ""
	@echo "    S3 API → http://floci.k8s.orb.local (any non-empty credentials, region $(S3_REGION))"

opa:
	@echo "==> [1/2] Applying OPA manifests..."
	kubectl apply -k infra/kubernetes/opa
	@echo "==> [2/2] Waiting for OPA to be ready..."
	kubectl rollout status deployment/opa -n opa --timeout=120s

redis:
	@echo "==> [1/2] Applying Redis manifests..."
	kubectl apply -k infra/kubernetes/redis
	@echo "==> [2/2] Waiting for Redis to be ready..."
	kubectl rollout status deployment/redis -n redis --timeout=120s

ratelimit: redis
	@echo "==> [1/2] Applying ratelimit manifests..."
	kubectl apply -k infra/kubernetes/ratelimit
	@echo "==> [2/2] Waiting for ratelimit to be ready..."
	kubectl rollout status deployment/ratelimit -n ratelimit --timeout=120s

infra: kubernetes istio keycloak floci opa redis ratelimit

clean:
	@echo "==> Resetting OrbStack Kubernetes cluster..."
	orbctl stop
	orbctl reset -y

# ─────────────────────────────────────────────────────────────────────────────
# Applications
# Builds application JARs and container images.
# Usage: make deploy-bin-checker-service | make deploy-tokenization-service
# ─────────────────────────────────────────────────────────────────────────────
.PHONY: bin-checker-service push-bin-checker-service deploy-bin-checker-service

bin-checker-service:
	@echo "==> [1/1] Building container image local/apps/bin-checker-service:latest..."
	docker build -f apps/bin-checker-service/Dockerfile -t local/apps/bin-checker-service:latest .

push-bin-checker-service: bin-checker-service
	@echo "==> [1/1] Pushing $(REGISTRY)/bin-checker-service:latest..."
	docker tag local/apps/bin-checker-service:latest $(REGISTRY)/bin-checker-service:latest
	docker push $(REGISTRY)/bin-checker-service:latest

deploy-bin-checker-service:
	@echo "==> [1/2] Applying bin-checker-service manifests..."
	kubectl apply -k apps/bin-checker-service/infra/kubernetes
	@echo "==> [2/2] Restarting to pull $(REGISTRY)/bin-checker-service:latest and waiting for it to be ready..."
	kubectl rollout restart deployment/bin-checker-service -n bin-checker-service
	kubectl rollout status deployment/bin-checker-service -n bin-checker-service --timeout=120s
	@echo "    Done — http://bin-checker-service.k8s.orb.local"

.PHONY: tokenization-service push-tokenization-service deploy-tokenization-service

tokenization-service:
	@echo "==> [1/1] Building container image local/apps/tokenization-service:latest..."
	docker build -f apps/tokenization-service/Dockerfile -t local/apps/tokenization-service:latest .

push-tokenization-service: tokenization-service
	@echo "==> [1/1] Pushing $(REGISTRY)/tokenization-service:latest..."
	docker tag local/apps/tokenization-service:latest $(REGISTRY)/tokenization-service:latest
	docker push $(REGISTRY)/tokenization-service:latest

deploy-tokenization-service:
	@echo "==> [1/2] Applying tokenization-service manifests..."
	kubectl apply -k apps/tokenization-service/infra/kubernetes
	@echo "==> [2/2] Restarting to pull $(REGISTRY)/tokenization-service:latest and waiting for it to be ready..."
	kubectl rollout restart deployment/tokenization-service -n tokenization-service
	kubectl rollout status deployment/tokenization-service -n tokenization-service --timeout=120s
	@echo "    Done — http://tokenization-service.k8s.orb.local"

# ─────────────────────────────────────────────────────────────────────────────
# Policies
# Builds and publishes OPA policy bundles to Floci (S3).
# No local tooling required — uses ephemeral Docker containers.
# Usage: make build-policies | make publish-policies
# ─────────────────────────────────────────────────────────────────────────────
.PHONY: build-policies publish-policies

build-policies:
	@echo "==> [1/2] Running OPA policy tests..."
	docker run --rm \
		-v $(PWD)/apps/tokenization-service/policy:/src:ro \
		openpolicyagent/opa:latest \
		test /src -v
	@echo "==> [2/2] Building OPA bundle from apps/tokenization-service/policy/..."
	docker run --rm \
		-v $(PWD)/apps/tokenization-service/policy:/src:ro \
		-v /tmp:/out \
		openpolicyagent/opa:latest \
		build -b /src -o /out/tokenization-bundle.tar.gz

publish-policies: build-policies
	@echo "==> [1/1] Uploading bundle to Floci (S3)..."
	docker run --rm \
		-e AWS_ACCESS_KEY_ID=$(S3_ACCESS_KEY) -e AWS_SECRET_ACCESS_KEY=$(S3_SECRET_KEY) -e AWS_DEFAULT_REGION=$(S3_REGION) \
		-v /tmp/tokenization-bundle.tar.gz:/bundle.tar.gz:ro \
		$(AWS_CLI_IMAGE) \
		--endpoint-url http://floci.k8s.orb.local \
		s3 cp /bundle.tar.gz s3://opa-bundles/tokenization-service/bundle.tar.gz
	@echo ""
	@echo "    Bundle publicado → s3://opa-bundles/tokenization-service/bundle.tar.gz"
