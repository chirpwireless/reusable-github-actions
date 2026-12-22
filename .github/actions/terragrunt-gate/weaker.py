# Reads plan.json of each unit folder given and stops (rc 1) when an update would weaken an admission policy or undo a change made by
# hand in the cluster. It prints names and field names only. A changed CEL text cannot be judged here: it is printed for the reader.
import json, os, subprocess, sys, tempfile

TERRAFORM = os.environ.get("TERRAFORM", "terraform")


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
    if "Deny" in b.get("validationActions", []) and "Deny" not in a.get("validationActions", []):
        yield "no longer denies"
    for k in ("policyName", "matchResources", "paramRef"):
        if b.get(k) != a.get(k):
            yield k + " changes"


def policy(b, a):
    if a.get("failurePolicy", "Fail") != "Fail" and b.get("failurePolicy", "Fail") == "Fail":
        yield "failurePolicy is no longer Fail"
    for k in ("matchConstraints", "matchConditions", "paramKind"):
        if b.get(k) != a.get(k):
            yield k + " changes"
    if len(a.get("validations", [])) < len(b.get("validations", [])):
        yield "has fewer validations"


stops, notes = [], []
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
        if before.get("yaml_incluster") != before.get("live_manifest_incluster"):
            stops.append(where + " was changed in the cluster by hand: applying would undo it")
            continue
        try:
            b, a = decode(before["yaml_body"]), decode(after["yaml_body"])
            kind = a["kind"]
            if any(b[k] != a[k] for k in ("apiVersion", "kind")) or b["metadata"]["name"] != a["metadata"]["name"]:
                raise ValueError("it becomes another object")
            if kind == "ValidatingAdmissionPolicyBinding":
                weaker = list(binding(b["spec"], a["spec"]))
            elif kind == "ValidatingAdmissionPolicy":
                weaker = list(policy(b["spec"], a["spec"]))
                if not weaker and b != a:
                    notes.append("%s: the text of the check changes" % where)
            elif kind == "ConfigMap":
                weaker = []
                bd, ad = b.get("data") or {}, a.get("data") or {}
                notes.append("%s: rows change: %s" % (where, ", ".join(sorted(k for k in set(bd) | set(ad) if bd.get(k) != ad.get(k)))))
            else:
                raise ValueError("%s is not a kind this check knows" % kind)
        except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError) as e:
            weaker = [str(e) if type(e) is ValueError else "cannot be checked (%s)" % type(e).__name__]
        stops += ["%s %s" % (where, w) for w in weaker]

lines = ["Read these by eye, no program judged them:"] + notes if notes else []
if stops:
    lines += ["Not applied, a person of the on-call applies it on the owner's word:"] + stops
if lines:
    print("\n".join(lines))
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
        f.write("\n".join(lines) + "\n")
if stops:
    print("::error::not applied, a protection would become weaker or a manual change would be undone: " + "; ".join(stops[:20]))
    sys.exit(1)
