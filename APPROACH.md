# Approach

I kept this assignment deliberately simple: meet the README, prefer defaults, and skip production-scale extras.

## Container image

Multi-stage build: `golang:1.27` → `distroless/static-debian12:nonroot`.

- Distroless `:nonroot` runs as UID 65532 — "no root" without an extra `USER`
- `CGO_ENABLED=0` for a static binary on distroless
- Only `go.mod` + `main.go` are copied in; the auth secret stays out of the image (`SECRET_FILE_PATH` at runtime)
- [`.dockerignore`](.dockerignore) shrinks the build context; `COPY` still decides what lands in the image
- README mentions Go 1.24; Trivy found HIGH issues in that stdlib — bumped to **1.27** so CRITICAL/HIGH don’t ship ([failed Trivy gate on Go 1.24](https://github.com/shaharfreidenberg/echo-pong/actions/runs/47849856558/job/146735345675))

Local builds are single-arch (`linux/arm64` on Apple Silicon); Docker Desktop can’t load multi-arch. Multi-arch only on release via Buildx `--push` to private GHCR.

```bash
docker build -t echo-pong:local .
echo 'test-token' > /tmp/echo-pong-token
docker run --rm -d --name echo-pong -p 8080:8080 \
  -e SECRET_FILE_PATH=/secrets/token \
  -v /tmp/echo-pong-token:/secrets/token:ro \
  echo-pong:local
# after ~10s (app startup sleep):
curl http://localhost:8080/health
curl -H 'Authorization: test-token' http://localhost:8080/ping
docker stop echo-pong && rm /tmp/echo-pong-token
```

## Releases

Release chain is `tag` → `release`; chart checks run separately on PRs:

| Workflow | Trigger | Role |
|----------|---------|------|
| [`tag.yml`](.github/workflows/tag.yml) | push to `main` (app paths: `main.go`, `go.mod`, Dockerfile, …) | Commits since last tag → next semver → push `v*` |
| [`release.yml`](.github/workflows/release.yml) | push of `v*` tags only | Parallel `image-release` + `binary-release` |
| [`chart-validation.yml`](.github/workflows/chart-validation.yml) | PR `opened` / `synchronize` on `k8s/**` (or the workflow file) | `helm lint` + `helm template` (summary + artifact); checked with [#1 fail](https://github.com/shaharfreidenberg/echo-pong/pull/1) / [#2 pass](https://github.com/shaharfreidenberg/echo-pong/pull/2) |

Repo secret `**TAG_TOKEN**` (PAT with `contents: write`) is required so the tag push can start `release.yml` — default `GITHUB_TOKEN` cannot.

I could have merged tag + release into one workflow and skipped the PAT, but then publish wouldn’t be a plain “push a `v*` tag” path — I wanted `release.yml` independently testable with a local tag push.

**Conventional Commits:**

- `tag.yml`: `feat` → minor, `fix` → patch, `!` → major; `chore`/docs skip; only considers commits that touch the Go app / image / GoReleaser paths (so a `fix:` on the chart or docs does not release)

**Image:** amd64 build → Trivy CRITICAL/HIGH gate → Buildx multi-arch push to `ghcr.io/<owner>/echo-pong`

- Scan is amd64-only (`load` can’t import multi-arch); still a fair gate before the dual-arch push
- Tags: semver + `latest`
- Arm64 via QEMU on the amd64 runner (one job). Alternative: native matrix per arch, then merge manifests — more moving parts than needed here

**Binary:** [`.goreleaser.yaml`](.goreleaser.yaml) builds `ping-pong-game` for `linux`/`darwin` × `amd64`/`arm64` (CGO off)

- Ships `checksums.txt`
- Full-depth checkout so GoReleaser can write the changelog

**Deploy:**

- CD stops at GHCR / GitHub Releases — cluster demo is local Minikube only

**Try a released binary** (CLI still needs `SECRET_FILE_PATH`; `--password` must match the file)

```bash
gh release download v0.0.2 -p '*darwin_arm64.tar.gz' && tar xzf echo-pong_0.0.2_darwin_arm64.tar.gz
echo test > /tmp/token
SECRET_FILE_PATH=/tmp/token ./ping-pong-game --mode=cli --password=test ping
```

## Kubernetes

Minimal Helm chart in [`k8s/`](k8s/) for the **local** Minikube demo — not deployed from Actions; PRs only run `helm lint` / `helm template` via [`chart-validation.yml`](.github/workflows/chart-validation.yml).

**Values vs templates:** Values only for knobs we change without editing templates — `image.tag`, `port` (`PORT` + `containerPort`), `ingress.host`, external secret *names*. Everything else is hardcoded on purpose (replicas, resources, ARM preference, image repo, ingress class, security context, Exact paths, NetworkPolicy, PDB).

- **2 replicas** + rolling `maxUnavailable: 0`; PDB `minAvailable: 1` for voluntary disruptions (drain / node upgrades)
- Probes on `/health` wait past the app’s **10s** startup sleep
- Non-root (65532), read-only root FS; auth token via Secret file mount (`SECRET_FILE_PATH`)
- Modest CPU/memory **requests + limits** (scheduling + cap runaway)
- Soft preferred **ARM64** affinity
- Ingress (`echo-pong.test` → Service `echo-pong`): `pathType: Exact` for `/`, `/ping`, `/pong` only — enumerate routes, but `/health` stays off the public host
- NetworkPolicy: ingress from `ingress-nginx` only; deny-all pod egress (app doesn’t call out; image pulls are kubelet → registry)
- Secrets under `secrets/` (gitignored, not in the chart): `app-secret.yaml`, `ghcr-pull.yaml`

```bash
# One-time cluster (ingress addon)
minikube start && minikube addons enable ingress

cd /path/to/echo-pong                # repo root (secrets/ + k8s/)
# Namespace first so secrets exist before pods start (pull + token mount)
kubectl create namespace echo-pong   # once; AlreadyExists is fine on re-run
kubectl apply -f secrets/            # local only — fill ghcr-pull PAT first
helm upgrade --install echo-pong ./k8s -n echo-pong
# After a release, bump the pin in one place:
helm upgrade --install echo-pong ./k8s -n echo-pong --set image.tag=v0.0.2

# Ingress smoke (Docker Desktop Mac: tunnel → 127.0.0.1; Host selects the rule)
minikube tunnel   # separate terminal; leave running
curl -H 'Host: echo-pong.test' -H 'Authorization: test-token' http://127.0.0.1/ping
curl -H 'Host: echo-pong.test' -H 'Authorization: test-token' http://127.0.0.1/pong
curl -H 'Host: echo-pong.test' http://127.0.0.1/health   # expect 404 — Exact paths omit /health
```

## Further considerations

Beyond this Minikube demo, a real setup would still need choices like:

- **Workloads:** rollout strategy, requests/limits (Guaranteed vs Burstable), HPA sized with the PDB, anti-affinity / topology spread so replicas aren’t fate-sharing on one node or AZ
- **Identity & secrets:** pull identity instead of long-lived PATs, app secrets via External Secrets
- **Edge:** TLS at the ingress
- **Release channels:** image refs (digest vs semver / SHA — immutability vs clarity), staging vs prod (e.g. `v0.1.5-rc.1` or commit-SHA, then immutable `v0.1.5`), package the Helm chart to OCI (e.g. GHCR) alongside the image, GitOps (e.g. Argo CD) promoting chart/image pins beyond “publish to GHCR”

## AI usage

I used Cursor with a keep-it-simple constraint (defaults over extras, comments only when non-obvious). That sped up Docker/Actions/k8s scaffolding; the main risk was over-building, so the constraint pushed back on that.
