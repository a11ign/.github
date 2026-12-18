# A11-708 step 2 of 2: drop toolchain from the two Octo STS policies

Removes `toolchain` from `repositories:` in `nightly-ruleset-read-org.sts.yaml` and `renovate.sts.yaml`
(the repository moved to hey-proxie/toolchain on 2026-12-18) and de-numbers the nightly policy's header.

Acceptance:
```bash
! grep -n 'toolchain' .github/chainguard/*.sts.yaml
bash .github/tests/merge-flow.test.sh
gh api repos/a11ign/a11ign/contents/.agent-org/project.json --jq .content | base64 -d > "${TMPDIR:?}/project.json"
node -e '
const fs=require("fs");const p=JSON.parse(fs.readFileSync(process.argv[1]));
const a=p.code.map(c=>c.repo.split("/")[1]).sort();
const t=fs.readFileSync(".github/chainguard/nightly-ruleset-read-org.sts.yaml","utf8");
const y=t.slice(t.indexOf("\nrepositories:")).split("\n").slice(2).map(l=>l.replace(/^\s*-\s*/,"").trim()).filter(Boolean).sort();
process.exit(JSON.stringify(a)===JSON.stringify(y)?0:1)' "${TMPDIR:?}/project.json"
```
