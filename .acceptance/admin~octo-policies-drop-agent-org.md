The two organisation policies of Octo STS name only repositories a11ign still owns. `agent-org` moved to another organisation, and GitHub refuses the whole token when one name in the list is not there.

Acceptance:
gh api repos/a11ign/a11ign/contents/.agent-org/project.json --jq .content | base64 -d > "${TMPDIR:?}/project.json"
node -e 'const fs=require("node:fs");const want=JSON.parse(fs.readFileSync(process.env.TMPDIR+"/project.json","utf8")).code.map((c)=>c.repo.split("/")[1]).sort().join();for(const f of ["renovate","nightly-ruleset-read-org"]){const t=fs.readFileSync(".github/chainguard/"+f+".sts.yaml","utf8");const has=t.slice(t.indexOf("\nrepositories:")).split("\n").filter((l)=>l.startsWith("  - ")).map((l)=>l.slice(4)).sort().join();if(has!==want){console.error(f,has,want);process.exit(1)}}'
