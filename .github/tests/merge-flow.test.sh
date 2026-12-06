#!/usr/bin/env bash
# Behaviour tests for the merge flow (A11-274): each case runs a workflow step's `run:` block AS IT IS WRITTEN in the YAML, so a broken
# `gh api` call, `jq` filter or shell test fails here, where a grep of the file's text would still pass.
#
#   - `auto-arm.yml`'s `relay` step: it passes while `main` has no copy of the file that takes a `pr`, and fails on any other refusal.
#   - `auto-arm.yml`'s `flow` step, in both jobs that arm: it may say `ready=true` only when `main`'s rules hold a merge queue, an approving
#     review and the required `gate`. On any other `main` an arm is an immediate merge, so the step must stay closed. `gh` is a stub that
#     prints a fixture of `GET repos/<repo>/rules/branches/main`, so nothing here reaches GitHub.
#   - `auto-arm.yml`'s triggers, `if:`s and policy (A11-536): no `pull_request_target` (GitHub never starts it on a public repository), `relay` the only job a
#     pull request's event reaches, the minting jobs `arm` and `arm-approved` only on `main`'s copy, and the Octo STS policy admitting only `push` and
#     `workflow_dispatch` on `refs/heads/main`. The `if:`s are EVALUATED event by event, and no workflow in the repository may declare `pull_request_target`.
#   - `gate.yml`'s validate step, on a pull request (the merge of its head into its base) and on a merge-queue entry (`QUEUE_BASE` set):
#     every workflow file the change adds or edits is validated, an earlier commit of a queue entry included, and a diff that cannot be
#     taken fails the job. `npx` is a stub standing in for `@action-validator/cli`: it refuses a file containing `runz-on:`, so the cases
#     test which files the step hands it and what it does with the answers, offline.
#
# Run from the repository root: `bash .github/tests/merge-flow.test.sh`. Needs bash, git, jq and python3 with PyYAML (all on GitHub's Ubuntu runners).
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "${WORK:?}"' EXIT
failures=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; failures=$((failures + 1)); }

# The `run:` block of each step in <job> whose <key> is <value>, written to <out>.<n> (1, 2, ...); prints how many it wrote.
extract_runs() {
  python3 -I - "$@" <<'PY'
import sys, yaml
path, jobs, key, value, out = sys.argv[1:]
workflow = yaml.safe_load(open(path))
written = 0
for job in jobs.split(","):
    for step in workflow["jobs"][job]["steps"]:
        if step.get(key) == value:
            written += 1
            open(f"{out}.{written}", "w").write(step["run"])
print(written)
PY
}

# ---- auto-arm.yml: the `flow` guard ----------------------------------------------------------------------------------------------

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
# A stand-in for `gh`. It answers exactly two calls and fails on anything else: the guard's read of `main`'s rules, from $RULES_FIXTURE,
# and `relay`'s dispatch to `main`'s copy of auto-arm.yml, which succeeds when $DISPATCH_ANSWER is empty and otherwise fails printing it.
if [ "$1" = workflow ]; then
  [ "$*" = "workflow run auto-arm.yml --repo ${REPOSITORY} --ref main -f pr=${PULL_REQUEST}" ] || { echo "unexpected gh call: $*" >&2; exit 2; }
  [ -z "${DISPATCH_ANSWER:-}" ] || { echo "$DISPATCH_ANSWER" >&2; exit 1; }
  exit 0
fi
[ "${GH_FAIL:-}" = 1 ] && { echo "gh: HTTP 502" >&2; exit 1; }
[ "$#" -eq 2 ] && [ "$1" = api ] && [ "$2" = "repos/${GH_REPO}/rules/branches/main" ] || { echo "unexpected gh call: $*" >&2; exit 2; }
cat "$RULES_FIXTURE"
STUB
chmod +x "$WORK/bin/gh"

merge_queue='{ "type": "merge_queue", "parameters": { "merge_method": "MERGE" } }'
review() { echo "{ \"type\": \"pull_request\", \"parameters\": { \"required_approving_review_count\": $1 } }"; }
checks() { echo "{ \"type\": \"required_status_checks\", \"parameters\": { \"required_status_checks\": [ { \"context\": \"$1\", \"integration_id\": 15368 } ] } }"; }
deletion='{ "type": "deletion" }'
no_force='{ "type": "non_fast_forward" }'

# name | rules JSON | whether the guard may open
guard_cases=(
  "the whole flow (announcement-emulator's rules)|[$merge_queue, $(review 1), $(checks gate), $deletion, $no_force]|open"
  "no rules at all (a11ign.github.io before the admin acts)|[]|closed"
  "only main-protected (this repository before the admin acts)|[$deletion, $no_force, $(review 1)]|closed"
  "no merge queue|[$(review 1), $(checks gate)]|closed"
  "no approving review required|[$merge_queue, $(review 0), $(checks gate)]|closed"
  "no review rule|[$merge_queue, $(checks gate)]|closed"
  "a required check that is not gate|[$merge_queue, $(review 1), $(checks build)]|closed"
  "no required checks|[$merge_queue, $(review 1)]|closed"
)

count=$(extract_runs "$ROOT/.github/workflows/auto-arm.yml" arm,arm-approved id flow "$WORK/flow")
if [ "$count" = 2 ]; then pass "auto-arm.yml has a flow step in arm and in arm-approved"; else fail "auto-arm.yml: expected 2 flow steps in arm and arm-approved, found $count"; fi

# Each step runs as Actions runs it: `bash -e`, with GITHUB_OUTPUT a file.
run_flow() { # <script> <fixture> [GH_FAIL] -> sets flow_rc and flow_output
  local output="$WORK/github-output"; : > "$output"
  PATH="$WORK/bin:$PATH" GH_REPO=a11ign/example RULES_FIXTURE="$2" GH_FAIL="${3:-}" GITHUB_OUTPUT="$output" \
    bash -e "$1" > "$WORK/flow-stdout" 2>&1
  flow_rc=$?
  flow_output=$(cat "$output")
}

for n in $(seq 1 "$count"); do
  for case in "${guard_cases[@]}"; do
    IFS='|' read -r name rules want <<<"$case"
    printf '%s\n' "$rules" > "$WORK/rules.json"
    run_flow "$WORK/flow.$n" "$WORK/rules.json"
    if [ "$want" = open ]; then
      [ "$flow_rc" = 0 ] && [ "$flow_output" = "ready=true" ] && pass "flow step $n opens on $name" \
        || fail "flow step $n should open on $name (exit $flow_rc, output '$flow_output')"
    else
      [ "$flow_rc" = 0 ] && [ -z "$flow_output" ] && grep -q '::notice::AUTO-ARM: main has no merge flow yet' "$WORK/flow-stdout" \
        && pass "flow step $n stays closed, with a notice, on $name" \
        || fail "flow step $n should stay closed with a notice on $name (exit $flow_rc, output '$flow_output')"
    fi
  done
  # A read that fails must not open the guard: the step fails (red, so it is seen) and writes nothing.
  run_flow "$WORK/flow.$n" "$WORK/rules.json" 1
  [ "$flow_rc" != 0 ] && [ -z "$flow_output" ] && pass "flow step $n fails closed when the rules cannot be read" \
    || fail "flow step $n should fail closed when the rules cannot be read (exit $flow_rc, output '$flow_output')"
done

# ---- auto-arm.yml: `relay` -----------------------------------------------------------------------------------------------------

# `relay` hands an approved pull request to `main`'s copy of auto-arm.yml. While `main` has no copy that takes a `pr` (none at all, before
# this file lands, or one with no `pr` input), there is nothing to hand it to: that is not the pull request's failure, so the job passes
# with a notice. Any other refusal stays red.
count=$(extract_runs "$ROOT/.github/workflows/auto-arm.yml" relay name "Hand the pull request to \`main\`'s copy of this workflow, which arms it only if it is approved and unheld (#4969)" "$WORK/relay")
if [ "$count" = 1 ]; then pass "auto-arm.yml's relay job has its one step"; else fail "auto-arm.yml: expected 1 relay step, found $count"; fi

# name | what GitHub answers the dispatch ("" is success) | the exit relay must end with
relay_cases=(
  "main's copy took the dispatch||0"
  "main has no copy of auto-arm.yml yet|could not create workflow dispatch event: HTTP 422: Workflow does not have 'workflow_dispatch' trigger (https://api.github.com/repos/a11ign/example/actions/workflows/1/dispatches)|0"
  "main's copy declares no pr input yet|could not create workflow dispatch event: HTTP 422: Unexpected inputs provided: [\"pr\"]|0"
  "any other refusal|could not create workflow dispatch event: HTTP 403: Resource not accessible by integration|nonzero"
)
for case in "${relay_cases[@]}"; do
  IFS='|' read -r name answer want <<<"$case"
  PATH="$WORK/bin:$PATH" REPOSITORY=a11ign/example PULL_REQUEST=7 DISPATCH_ANSWER="$answer" bash -e "$WORK/relay.1" > "$WORK/relay-stdout" 2>&1
  rc=$?
  if [ "$want" = 0 ]; then
    [ "$rc" = 0 ] && pass "relay passes when $name" || fail "relay should pass when $name (exit $rc: $(tail -1 "$WORK/relay-stdout"))"
  else
    [ "$rc" != 0 ] && pass "relay fails on $name" || fail "relay should fail on $name (exit 0)"
  fi
done

# ---- auto-arm.yml: triggers, `if:`s, the policy and the guard against `pull_request_target` (A11-536) --------------------------------

# GitHub never starts `pull_request_target` on a public repository since 2026-12-04, so only `main`'s copy of this file may mint, and it does so on `push` and
# `workflow_dispatch`. The Python below reads the YAML (a parse, not a grep: a comment that names the trigger is a mention) and EVALUATES the `if:`s event
# by event, with Actions' null coercion, so an expression that admits the wrong event fails here and not in production. It prints one `PASS`/`FAIL` line each.
policy_results=$(python3 -I - "$ROOT" <<'PY'
import os, re, sys, yaml

root = sys.argv[1]
workflow = yaml.safe_load(open(f"{root}/.github/workflows/auto-arm.yml"))
policy = yaml.safe_load(open(f"{root}/.github/chainguard/auto-arm.sts.yaml"))
policy_text = "\n".join(l for l in open(f"{root}/.github/chainguard/auto-arm.sts.yaml").read().splitlines() if not l.lstrip().startswith("#"))
on = workflow.get("on", workflow.get(True))  # PyYAML reads the bare key `on` as the boolean True
jobs = workflow["jobs"]


def say(ok, text):
    print(("PASS " if ok else "FAIL ") + text)


class Val:
    """A value as an Actions expression sees it: strings compare without case, everything else compares as a number, and null, '' and false are all 0."""
    def __init__(self, v): self.v = v
    def num(self):
        v = self.v
        if v is None or v == "": return 0.0
        if isinstance(v, str):
            try: return float(v)
            except ValueError: return float("nan")
        if isinstance(v, (dict, list)): return float("nan")  # an object or array never equals a scalar, null included
        return float(v)
    def __eq__(self, other):
        a, b = self.v, other.v
        if isinstance(a, str) and isinstance(b, str): return a.lower() == b.lower()
        return self.num() == other.num()
    def __ne__(self, other): return not self.__eq__(other)
    def __bool__(self): return bool(self.v)


def evaluate(expression, github):
    """The one shape of expression these `if:`s use: `github.<path>`, 'strings', false, null, ==, !=, &&, ||, parentheses and startsWith."""
    def path(name):
        value = github
        for key in name.split(".")[1:]:
            value = value.get(key) if isinstance(value, dict) else None
        return Val(value)
    def starts_with(value, prefix):
        return isinstance(value.v, str) and value.v.lower().startswith(prefix.v.lower())
    token = re.compile(r"github(?:\.[A-Za-z_]+)+|'[^']*'|\bfalse\b|\bnull\b|==|!=|&&|\|\||startsWith|[(),]|\s+")
    out, pos = [], 0
    while pos < len(expression):
        m = token.match(expression, pos)
        if not m: raise ValueError(f"unsupported expression text at {expression[pos:pos+30]!r}")
        t = m.group(0)
        pos = m.end()
        if t.startswith("github"): out.append(f"P({t!r})")
        elif t.startswith("'"): out.append(f"V({t[1:-1]!r})")
        elif t == "false": out.append("V(False)")
        elif t == "null": out.append("V(None)")
        elif t == "&&": out.append(" and ")
        elif t == "||": out.append(" or ")
        elif t == "startsWith": out.append("SW")
        else: out.append(t)
    return bool(eval("".join(out), {"__builtins__": {}}, {"P": path, "V": Val, "SW": starts_with}))


REPO = "a11ign/.github"
def pull_request(action="opened", draft=False, head=REPO, label=None, base_changed=False, actor="a-person"):
    event = {"action": action, "pull_request": {"draft": draft, "base": {"ref": "main"}, "head": {"repo": {"full_name": head}}, "number": 7}}
    if label is not None: event["label"] = {"name": label}
    if base_changed: event["changes"] = {"base": {"ref": {"from": "agent/x"}}}
    return {"event_name": "pull_request", "actor": actor, "repository": REPO, "event": event}
def review(state="approved", base="main", head=REPO, draft=False):
    return {"event_name": "pull_request_review", "actor": "a-reviewer", "repository": REPO,
            "event": {"action": "submitted", "review": {"state": state}, "pull_request": {"draft": draft, "base": {"ref": base}, "head": {"repo": {"full_name": head}}, "number": 7}}}
def dispatch(pr, ref="refs/heads/main"):
    return {"event_name": "workflow_dispatch", "actor": "a-person", "repository": REPO, "ref": ref, "event": {"inputs": {} if pr is None else {"pr": pr}}}
push = {"event_name": "push", "actor": "a-person", "repository": REPO, "ref": "refs/heads/main", "event": {}}

# POSITIVE CONTROL for the evaluator: it says yes and no, and reads null coercion.
control = [
    (evaluate("github.event_name == 'push' || github.event.inputs.pr == ''", push), True),
    (evaluate("github.event_name == 'x' && github.event.inputs.pr == ''", push), False),
    (evaluate("github.event.inputs.pr == ''", pull_request()), True),
    (evaluate("github.event.changes.base != null", pull_request()), False),
    (evaluate("github.event.changes.base != null", pull_request(base_changed=True)), True),
    (evaluate("startsWith(github.event.label.name, 'hold:')", pull_request(label="hold:ceo")), True),
    (evaluate("startsWith(github.event.label.name, 'hold:')", pull_request(label="bug")), False),
]
say(all(got == want for got, want in control), "POSITIVE CONTROL: the if: evaluator says yes and no, and reads Actions' null coercion")

# The triggers.
say("pull_request_target" not in on, "auto-arm.yml declares no pull_request_target trigger")
say(on.get("pull_request") == {"branches": ["main"], "types": ["opened", "ready_for_review", "reopened", "synchronize", "edited", "unlabeled"]},
    "auto-arm.yml's pull_request trigger carries relay's events and the base filter")
say(on.get("pull_request_review") == {"types": ["submitted"]}, "auto-arm.yml's pull_request_review trigger is submitted")
say("push" in on and "workflow_dispatch" in on, "auto-arm.yml keeps push (the sweep) and workflow_dispatch (arm-approved, the manual kick)")
say(sorted(on) == ["pull_request", "pull_request_review", "push", "workflow_dispatch"], "auto-arm.yml's triggers are those four and no other")

# The minting jobs never run the branch's copy of the file.
branch_copy = [pull_request(), pull_request(action="synchronize"), pull_request(draft=True), review(), review(state="commented")]
for name in ("arm", "arm-approved"):
    say(not any(evaluate(jobs[name]["if"], e) for e in branch_copy), f"{name} (it mints) runs on no pull_request or pull_request_review event: that is the branch's copy")

# The sweep.
sweep = jobs["arm"]["if"]
say(evaluate(sweep, push), "arm (the sweep) runs on a push")
say(evaluate(sweep, dispatch("")), "arm runs on a dispatch with an empty pr input (the manual kick)")
say(evaluate(sweep, dispatch(None)), "arm runs on a dispatch with no pr input at all")
say(not evaluate(sweep, dispatch("7")), "arm does not run on a dispatch that names a pull request: that is arm-approved's")
say(not evaluate(sweep, pull_request()) and not evaluate(sweep, review()), "arm does not run on a pull request's event or a review")
say(jobs["arm"].get("continue-on-error") is True and jobs["arm"]["concurrency"] == {"group": "auto-arm", "cancel-in-progress": False},
    "arm keeps continue-on-error and its own concurrency group")

# Both arming jobs arm only when `main` has the merge flow (A11-274): the arming step waits on the `flow` step's output, whatever else changes around it.
for name in ("arm", "arm-approved"):
    steps = jobs[name]["steps"]
    flow_at = [i for i, st in enumerate(steps) if st.get("id") == "flow"]
    arming = [st for st in steps if "gh pr merge" in st.get("run", "")]
    say(len(flow_at) == 1 and len(arming) == 1 and steps.index(arming[0]) > flow_at[0] and arming[0].get("if") == "steps.flow.outputs.ready == 'true'",
        f"{name}'s arming step comes after the flow step and runs only when it says ready=true")

# arm-approved.
approved = jobs["arm-approved"]["if"]
say(evaluate(approved, dispatch("7")) and not evaluate(approved, dispatch("7", ref="refs/heads/agent/x")) and not evaluate(approved, dispatch(""))
    and not evaluate(approved, push), "arm-approved runs on a dispatch of main that names a pull request, and on nothing else")

# relay.
relay = jobs["relay"]
yes = {
    "an approving review": review(), "an approving review of a draft": review(draft=True),
    "opened": pull_request(), "ready_for_review": pull_request(action="ready_for_review"), "reopened": pull_request(action="reopened"),
    "synchronize": pull_request(action="synchronize"), "edited with a base change": pull_request(action="edited", base_changed=True),
    "unlabeled for a hold: label": pull_request(action="unlabeled", label="hold:ceo"),
    "a pull-request event Dependabot started": pull_request(action="synchronize", actor="dependabot[bot]"),
}
no = {
    "a CHANGES_REQUESTED review": review(state="changes_requested"), "a COMMENTED review": review(state="commented"),
    "an approving review of a pull request whose base is not main": review(base="agent/x"),
    "an approving review of a fork's head": review(head="someone/.github"),
    "a draft": pull_request(draft=True), "a fork's pull request": pull_request(head="someone/.github"),
    "edited without a base change (a retitle)": pull_request(action="edited"),
    "unlabeled for a label that is not a hold": pull_request(action="unlabeled", label="bug"),
    "a push": push, "a workflow_dispatch": dispatch("7"),
}
# Events that carry a same-repository pull_request payload but are not the two relay rides: only relay's event-name clauses can refuse them (a push or a dispatch
# has a null pull_request, which the head clause refuses on its own, so those two cases alone would not notice a missing event-name clause).
no["a pull_request_target event (GitHub does not start it; it must not be re-admitted)"] = {**pull_request(), "event_name": "pull_request_target"}
no["a pull_request_review_comment event"] = {**review(), "event_name": "pull_request_review_comment"}
no["a push event that carries a same-repository pull_request payload"] = {**pull_request(), "event_name": "push"}
for label, event in yes.items(): say(evaluate(relay["if"], event), f"relay runs on {label}")
for label, event in no.items(): say(not evaluate(relay["if"], event), f"relay does NOT run on {label}")
say(relay.get("concurrency") == {"group": "auto-arm-relay-${{ github.event.pull_request.number }}", "cancel-in-progress": True},
    "relay holds one concurrency group per pull request, newest wins")
say(relay.get("permissions") == {"actions": "write"}, "relay holds actions: write and nothing else (no id-token)")
say(not any(str(s.get("uses", "")).startswith("octo-sts/action@") for s in relay["steps"]), "relay mints nothing")

# The policy: it admits exactly the two runs of main's copy, and nothing a pull request starts.
def minted(claims):
    return (re.fullmatch(policy["subject_pattern"], claims["sub"]) is not None
            and all(re.fullmatch(pattern, claims[key]) is not None for key, pattern in policy["claim_pattern"].items()))
main_sub = "repo:a11ign@320310787/.github@1410838089:ref:refs/heads/main"
main_ref = "a11ign/.github/.github/workflows/auto-arm.yml@refs/heads/main"
say(policy["subject_pattern"] == r"repo:a11ign@320310787/\.github@1410838089:ref:refs/heads/main", "the policy's subject is main's ref in this repository, and nothing else")
say(policy["claim_pattern"] == {"job_workflow_ref": r"a11ign/\.github/\.github/workflows/auto-arm\.yml@refs/heads/main", "event_name": "push|workflow_dispatch"},
    "the policy binds exactly main's auto-arm.yml and the events push and workflow_dispatch")
say(minted({"sub": main_sub, "job_workflow_ref": main_ref, "event_name": "push"}), "the policy mints for the sweep (a push to main)")
say(minted({"sub": main_sub, "job_workflow_ref": main_ref, "event_name": "workflow_dispatch"}), "the policy mints for arm-approved (a dispatch on main)")
refused = {
    "pull_request_target (main's copy, which GitHub no longer starts)": {"sub": "repo:a11ign@320310787/.github@1410838089:pull_request", "job_workflow_ref": main_ref, "event_name": "pull_request_target"},
    "pull_request (the branch's copy)": {"sub": "repo:a11ign@320310787/.github@1410838089:pull_request", "job_workflow_ref": "a11ign/.github/.github/workflows/auto-arm.yml@refs/pull/7/merge", "event_name": "pull_request"},
    "a pull request's subject on main's workflow ref": {"sub": "repo:a11ign@320310787/.github@1410838089:pull_request", "job_workflow_ref": main_ref, "event_name": "workflow_dispatch"},
    "a dispatch on another branch": {"sub": "repo:a11ign@320310787/.github@1410838089:ref:refs/heads/agent/x", "job_workflow_ref": "a11ign/.github/.github/workflows/auto-arm.yml@refs/heads/agent/x", "event_name": "workflow_dispatch"},
    "another workflow on main": {"sub": main_sub, "job_workflow_ref": "a11ign/.github/.github/workflows/gate.yml@refs/heads/main", "event_name": "push"},
    "a pull_request_review": {"sub": main_sub, "job_workflow_ref": main_ref, "event_name": "pull_request_review"},
}
for label, claims in refused.items(): say(not minted(claims), f"the policy refuses {label}")
say("pull_request_target" not in policy_text, "the policy admits no pull_request_target (outside its comments)")
say(policy["permissions"] == {"pull_requests": "write", "contents": "write", "workflows": "write"}, "the policy's grant is unchanged: pull-request, contents and workflows write")

# THE GUARD: no workflow here may trigger on `pull_request_target`, so a new one is red in the pull request that adds it. It reads the PARSED `on` in any of the
# three shapes GitHub accepts. There is NO exemption: this repository has no generated `dependabot-auto.yml` (the other repositories' guards exempt that one
# file until A11-534 regenerates it), so every workflow here is held to it.
TRIGGER = "pull_request_target"
def triggers_of(text):
    doc = yaml.safe_load(text) or {}
    on_ = doc.get("on", doc.get(True))
    if isinstance(on_, str): return [on_]
    if isinstance(on_, list): return [str(t) for t in on_]
    if isinstance(on_, dict): return list(on_)
    return []

with_trigger = "on:\n  pull_request_target:\n    types: [opened]\njobs: {}\n"
say(all([TRIGGER in triggers_of(with_trigger), TRIGGER in triggers_of("on: [push, pull_request_target]\njobs: {}\n"), TRIGGER in triggers_of("on: pull_request_target\njobs: {}\n")]),
    "POSITIVE CONTROL: the guard sees the trigger in the map, list and string forms")
say(TRIGGER not in triggers_of("# pull_request_target: gone\non:\n  pull_request:\njobs:\n  a:\n    if: github.event_name != 'pull_request_target'\n    steps:\n      - run: echo pull_request_target\n")
    and TRIGGER not in triggers_of("on:\n  workflow_run:\n    workflows: [pull_request_target]\njobs: {}\n"),
    "POSITIVE CONTROL: a comment, an if: expression, a string or a value under another trigger is a mention, not the trigger")
names = sorted(n for n in os.listdir(f"{root}/.github/workflows") if re.search(r"\.ya?ml$", n))
say(len(names) >= 3 and "auto-arm.yml" in names, f"the guard reads this repository's workflows, not an empty directory ({len(names)} files)")
offenders = [n for n in names if TRIGGER in triggers_of(open(f"{root}/.github/workflows/{n}").read())]
say(not offenders, "no workflow declares pull_request_target" + (f" -- GitHub never starts it on a public repository, so these never run: {', '.join(offenders)}" if offenders else ""))
PY
)
policy_rc=$?
if [ "$policy_rc" != 0 ] || [ -z "$policy_results" ]; then
  fail "auto-arm.yml triggers, if: and policy checks did not run (python exit $policy_rc)"
else
  while IFS= read -r line; do
    case "$line" in
      PASS\ *) pass "${line#PASS }" ;;
      FAIL\ *) fail "${line#FAIL }" ;;
      *) fail "unexpected output from the trigger checks: $line" ;;
    esac
  done <<<"$policy_results"
fi

# ---- gate.yml: the validate step --------------------------------------------------------------------------------------------------

count=$(extract_runs "$ROOT/.github/workflows/gate.yml" gate name "Validate every workflow file the pull request, or the queue entry, changes" "$WORK/validate")
if [ "$count" = 1 ]; then pass "gate.yml has its validate step"; else fail "gate.yml: expected 1 validate step, found $count"; fi
python3 -I -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])); on=d.get("on", d.get(True)); sys.exit(0 if "merge_group" in on and "pull_request" in on else 1)' "$ROOT/.github/workflows/gate.yml" \
  && pass "gate.yml runs on pull_request and merge_group" || fail "gate.yml should run on pull_request and merge_group"

cat > "$WORK/bin/npx" <<'STUB'
#!/usr/bin/env bash
# A stand-in for `npx --yes @action-validator/cli@<version> <file>`: refuses a file with `runz-on:`, and records each file it is given.
[ "$1" = --yes ] && [[ "$2" == @action-validator/cli@* ]] && [ "$#" -eq 3 ] || { echo "unexpected npx call: $*" >&2; exit 2; }
echo "$3" >> "$VALIDATED_LOG"
! grep -q 'runz-on:' "$3"
STUB
chmod +x "$WORK/bin/npx"

valid_workflow='name: x
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi'
broken_workflow="${valid_workflow/runs-on/runz-on}"

# A scratch repository with a base commit (holding $BASE_WORKFLOW, a broken workflow, when it is set), then one commit per
# <path>=valid|broken|deleted|other. `pr` checks out the merge of that branch into
# its base (what `pull_request`'s checkout is); `queue` stays on the entry's head with QUEUE_BASE the base (what `merge_group`'s is).
validate_case() { # <name> <pr|queue> <want exit 0|nonzero> <expected validated files, space separated> <path=kind>...
  local name=$1 mode=$2 want=$3 expected=$4; shift 4
  local repo="$WORK/repo-$name" base
  rm -rf "${repo:?}"; mkdir -p "$repo/.github/workflows"
  git -C "$repo" init -q -b main; git -C "$repo" config user.email test@example.invalid; git -C "$repo" config user.name test
  echo base > "$repo/README.md"
  [ -z "${BASE_WORKFLOW:-}" ] || printf '%s\n' "$broken_workflow" > "$repo/$BASE_WORKFLOW"
  git -C "$repo" add -A; git -C "$repo" commit -qm base; base=$(git -C "$repo" rev-parse HEAD)
  for spec in "$@"; do
    mkdir -p "$repo/$(dirname "${spec%%=*}")" # `git rm` of a directory's last file removes the directory
    case "${spec#*=}" in
      deleted) git -C "$repo" rm -q "${spec%%=*}" ;;
      valid) printf '%s\n' "$valid_workflow" > "$repo/${spec%%=*}" ;;
      broken) printf '%s\n' "$broken_workflow" > "$repo/${spec%%=*}" ;;
      *) echo other > "$repo/${spec%%=*}" ;;
    esac
    git -C "$repo" add -A; git -C "$repo" commit -qm "change ${spec%%=*}"
  done
  local queue_base=""
  if [ "$mode" = pr ]; then
    local head; head=$(git -C "$repo" rev-parse HEAD); git -C "$repo" checkout -q "$base"; git -C "$repo" merge -q --no-ff -m merge "$head"
  else
    queue_base=$base
  fi
  : > "$WORK/validated"
  (cd "$repo" && PATH="$WORK/bin:$PATH" QUEUE_BASE="$queue_base" VALIDATED_LOG="$WORK/validated" bash -e "$WORK/validate.1" > /dev/null 2>&1)
  local rc=$? validated; validated=$(sort "$WORK/validated" | tr '\n' ' ' | sed 's/ $//')
  local ok=1
  if [ "$want" = 0 ]; then [ "$rc" = 0 ] || ok=0; else [ "$rc" != 0 ] || ok=0; fi
  [ "$validated" = "$expected" ] || ok=0
  [ "$ok" = 1 ] && pass "validate: $name" || fail "validate: $name (exit $rc, validated '$validated'; want exit $want, validated '$expected')"
}

W=.github/workflows
validate_case "a pull request that changes no workflow" pr 0 "" other.txt=other
validate_case "a pull request with a valid workflow" pr 0 "$W/a.yml" $W/a.yml=valid
validate_case "a pull request with a broken workflow" pr nonzero "$W/a.yml" $W/a.yml=broken
validate_case "a pull request with two broken workflows validates both" pr nonzero "$W/a.yml $W/b.yaml" $W/a.yml=broken $W/b.yaml=broken
validate_case "a queue entry that changes no workflow" queue 0 "" other.txt=other
validate_case "a queue entry of two commits, both valid" queue 0 "$W/a.yml $W/b.yml" $W/a.yml=valid $W/b.yml=valid
validate_case "a queue entry whose broken workflow is in its first commit" queue nonzero "$W/a.yml $W/b.yml" $W/a.yml=broken $W/b.yml=valid
validate_case "a queue entry whose broken workflow is in its last commit" queue nonzero "$W/a.yml $W/b.yaml" $W/a.yml=valid $W/b.yaml=broken
# A deleted workflow leaves nothing to validate, even one that was broken before the change deleted it.
BASE_WORKFLOW=$W/old.yml validate_case "a pull request that deletes a workflow" pr 0 "" $W/old.yml=deleted
BASE_WORKFLOW=$W/old.yml validate_case "a queue entry that deletes a workflow and adds a valid one" queue 0 "$W/a.yml" $W/old.yml=deleted $W/a.yml=valid

# A base the checkout does not hold: the diff fails, and so must the job (never "No workflow file changed").
repo="$WORK/repo-unreachable"; mkdir -p "$repo"; git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.invalid; git -C "$repo" config user.name test
echo x > "$repo/f"; git -C "$repo" add -A; git -C "$repo" commit -qm x
(cd "$repo" && PATH="$WORK/bin:$PATH" QUEUE_BASE=0123456789abcdef0123456789abcdef01234567 VALIDATED_LOG="$WORK/validated" bash -e "$WORK/validate.1" > /dev/null 2>&1)
[ "$?" != 0 ] && pass "validate: a queue base the checkout cannot reach fails the job" || fail "validate: a queue base the checkout cannot reach should fail the job (exit 0)"

echo
if [ "$failures" -eq 0 ]; then echo "merge-flow tests: all passed"; else echo "merge-flow tests: $failures failed"; fi
[ "$failures" -eq 0 ]
