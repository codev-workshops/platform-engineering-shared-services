# QuickApp local CI/CD

Run on a Linux amd64 VM with Docker Engine, Git, curl, OpenSSL, free ports
8080/8443/5001/9418, and outbound access to GitHub and public image registries.
AWS connectivity and credentials are not needed.

## Install the CLIs

```bash
mkdir -p ~/.local/bin
export PATH="$HOME/.local/bin:$PATH"
curl -fL https://kind.sigs.k8s.io/dl/v0.33.0/kind-linux-amd64 -o ~/.local/bin/kind
curl -fL https://dl.k8s.io/release/v1.37.4/bin/linux/amd64/kubectl -o ~/.local/bin/kubectl
curl -fL https://github.com/argoproj/argo-cd/releases/download/v3.6.6/argocd-linux-amd64 -o ~/.local/bin/argocd
curl -fL https://get.helm.sh/helm-v4.3.3-linux-amd64.tar.gz | tar -xzO linux-amd64/helm > ~/.local/bin/helm
curl -fL https://github.com/nektos/act/releases/download/v0.2.99/act_Linux_x86_64.tar.gz | tar -xzO act > ~/.local/bin/act
chmod 0755 ~/.local/bin/{kind,kubectl,argocd,helm,act}
```

## Run the same delivery workflow locally

Start from sibling checkouts of all three repositories containing the delivery
changes. Run the following from the shared services checkout:

```bash
./scripts/local-up.sh
./scripts/local-git.sh ../quickapp-iac
./scripts/local-db-secret.sh
kubectl --context kind-quickapp-local apply -f ../quickapp-iac/gitops/local.yaml
cd ../quickapp-monolith
act push -W .github/workflows/cd-dev.yml --network host \
  -P ubuntu-24.04=ghcr.io/catthehacker/ubuntu:act-24.04 \
  --var QUICKAPP_REGISTRY=localhost:5001 \
  --var QUICKAPP_IAC_REPOSITORY_URL=git://127.0.0.1:9418/quickapp-iac.git \
  --var QUICKAPP_IAC_IMAGE_VALUES=environments/local/image-values.yaml
```

Run `act` only from a clean checkout so the image tag identifies its contents.
The registry and writable Git endpoint are unauthenticated and bound to loopback
on the VM; the cluster accesses them over the kind Docker network. They are
for this isolated VM only. Calico enforces the app namespace network policies.
The local SQL Server Developer instance is disposable. No external DNS,
monitoring, public ingress or Let's Encrypt is installed. ingress-nginx mirrors
the existing platform; it is retired upstream and is not a recommendation for
new production deployments.

```bash
curl -fsS http://localhost:5001/v2/_catalog
curl -fsS http://localhost:5001/v2/workshop/quickapp-monolith/tags/list
git ls-remote git://127.0.0.1:9418/quickapp-iac.git refs/heads/cd-dev
kubectl --context kind-quickapp-local -n argocd get applications
kubectl --context kind-quickapp-local -n quickapp-local get pods
curl -fkSs https://quickapp.localhost:8443/healthz
```

The app is at `https://quickapp.localhost:8443/` (self-signed TLS). To access
Argo CD, use `kubectl --context kind-quickapp-local -n argocd port-forward
svc/argocd-server 8081:80` and open `http://localhost:8081`.

Run `./scripts/local-down.sh` from the shared services checkout to remove the
cluster, registry, Git container, and local SQL data. The bare Git repository
under `quickapp-iac/.git/quickapp-local-mirror/` is retained; to seed a fresh
mirror after previous promotions, move that directory aside before running
`local-git.sh` again. It never force-pushes.
