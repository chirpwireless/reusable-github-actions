# Reads plan.json of each unit folder given and stops (rc 1) when an update would weaken an admission policy or undo a change made by
# hand in the cluster. It prints names and field names only. What it cannot judge, a changed CEL text above all, it prints for the reader.
# ALLOWED_FILE: committed lines "<id> <address>"; an id stands for one exact change from one exact live state and is of no use for another.
import hashlib, json, os, subprocess, sys, tempfile

TERRAFORM = os.environ.get("TERRAFORM", "terraform")
# what the provider computes; every other attribute is set by the unit
COMPUTED = {"yaml_body", "yaml_body_parsed", "yaml_incluster", "live_manifest_incluster", "live_uid", "uid", "id"}


def decode(body):
    # terraform's own yamldecode: the image has no YAML module, and the units read the same text with the same function
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "body.yaml"), "w") as f:
            f.write(body)
        out = subprocess.run([TERRAFORM, "console"], input='jsonencode(yamldecode(file("body.yaml")))\n', cwd=d, text=True,
                             capture_output=True, timeout=60)
    if out.returncode or not out.stdout.startswith('"'):
        raise ValueError("the manifest cannot be read")
    return json.loads(json.loads(out.stdout))


def binding(b, a):
    for action, lost in (("Deny", "no longer denies"), ("Audit", "is no longer in the audit log")):
        if action in b.get("validationActions", []) and action not in a.get("validationActions", []):
            yield lost
    for k in ("policyName", "matchResources", "paramRef"):
        if b.get(k) != a.get(k):
            yield k + " changes"


def policy(b, a):
    if (a.get("failurePolicy") or "Fail") != "Fail" and (b.get("failurePolicy") or "Fail") == "Fail":
        yield "failurePolicy is no longer Fail"
    for k in ("matchConstraints", "matchConditions", "paramKind"):
        if b.get(k) != a.get(k):
            yield k + " changes"
    if len(a.get("validations", [])) < len(b.get("validations", [])):
        yield "has fewer validations"


allowed = set()
if os.environ.get("ALLOWED_FILE"):
    with open(os.environ["ALLOWED_FILE"]) as f:
        allowed = {tuple(line.split(None, 1)) for line in f.read().splitlines() if line.strip() and not line.startswith("#")}
stops, notes, ids = [], [], []
for unit in sys.argv[1:]:
    with open(os.path.join(unit, "plan.json")) as f:
        plan = json.load(f)
    for rc in plan.get("resource_changes") or []:
        change = rc.get("change") or {}
        if change.get("actions") in (["no-op"], ["read"]):
            continue
        where = "%s: %s" % (unit, rc["address"])
        if change.get("actions") != ["update"] or rc.get("type") != "kubectl_manifest":
            stops.append(where + " is not an update of a manifest")
            continue
        before, after = change.get("before") or {}, change.get("after") or {}
        weaker = []
        try:
            live = before["live_manifest_incluster"]
            if before["yaml_incluster"] != live:
                weaker.append("was changed in the cluster by hand: applying would undo it")
            weaker += ["%s changes" % k for k in sorted(set(before) | set(after)) if k not in COMPUTED and before.get(k) != after.get(k)]
            b, a = decode(before["yaml_body"]), decode(after["yaml_body"])
            kind = a["kind"]
            if any(b[k] != a[k] for k in ("apiVersion", "kind")) or b["metadata"]["name"] != a["metadata"]["name"]:
                raise ValueError("it becomes another object")
            if kind == "ValidatingAdmissionPolicyBinding":
                weaker += binding(b["spec"], a["spec"])
                if b != a:
                    notes.append("%s: the binding changes, actions %s -> %s" % (where, *("+".join(x["spec"].get("validationActions", [])) for x in (b, a))))
            elif kind == "ValidatingAdmissionPolicy":
                weaker += policy(b["spec"], a["spec"])
                if b != a:
                    notes.append("%s: the text of the check changes" % where)
            elif kind == "ConfigMap":
                bd, ad = b.get("data") or {}, a.get("data") or {}
                if b != a:
                    notes.append("%s: rows change: %s" % (where, ", ".join(sorted(k for k in set(bd) | set(ad) if bd.get(k) != ad.get(k)))))
            else:
                raise ValueError("%s is not a kind this check knows" % kind)
        except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError) as e:
            stops.append("%s %s" % (where, e if type(e) is ValueError else "cannot be checked (%s)" % type(e).__name__))
            continue
        if weaker:
            line = (hashlib.sha256(json.dumps([where, live, before["yaml_body"], after]).encode()).hexdigest()[:32], where)
            if line in allowed:
                notes += ["%s %s: allowed by the committed line %s" % (where, w, line[0]) for w in weaker]
            else:
                stops += ["%s %s" % (where, w) for w in weaker]
                ids.append(" ".join(line))

lines = ["Read these by eye, no program judged them:"] + notes if notes else []
if stops:
    lines += ["Not applied:"] + stops
if ids:
    lines += ["If the owner agrees, these lines in the file of allowed changes let exactly this through:"] + ids
if lines:
    print("\n".join(lines))
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
        f.write("\n".join(lines) + "\n")
if stops:
    print("::error::not applied, a protection would become weaker or a manual change would be undone: " + "; ".join(stops[:20]))
    sys.exit(1)
