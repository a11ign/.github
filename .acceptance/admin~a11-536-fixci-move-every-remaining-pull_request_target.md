Closes A11-536 (step 12 of 12: .github's `auto-arm.yml`)

`.github/workflows/auto-arm.yml` no longer triggers on `pull_request_target`, which GitHub refuses to start on a public repository by default. A non-minting `relay` job on `pull_request` and `pull_request_review` dispatches `main`'s copy with `workflow_dispatch`, and only `main`'s copy mints (agent-org #2162's pattern, as the other eleven repositories' pull requests of this ticket ported it). The sweep `arm` keeps its job and its A11-274 `flow` guard, and runs only on a `push` to `main` and on a dispatch that names no pull request. `.github/chainguard/auto-arm.sts.yaml` admits only the subject `ref:refs/heads/main` and the events `push` and `workflow_dispatch`, and keeps its `repositories:` list. `.github/tests/merge-flow.test.sh` evaluates the `if:` expressions event by event, checks the policy against the claims of each run, and refuses any workflow in this repository that declares `pull_request_target`.

Acceptance:

```bash
# the workflow is valid
npx --yes @action-validator/cli@0.6.0 .github/workflows/auto-arm.yml
# the flow guard, relay's hand-off, the `if:` expressions evaluated event by event, the policy, and the guard that refuses the trigger
bash .github/tests/merge-flow.test.sh
# no workflow here declares the trigger (this prints nothing)
for f in .github/workflows/*.y*ml; do grep -qE '^[[:space:]]*pull_request_target:' "$f" && echo "$f"; done; true
```
