#!/usr/bin/env python3
"""Stand-in for the slice of the Prism Central v4 API that tools/image-channel uses.

    python3 tests/mock-pc.py PORT STATE_FILE

STATE_FILE holds {"categories": [...], "images": [...]} and is rewritten on every change,
so tests can read it. Faults are set with POST /mock/faults (JSON), cleared with {}:

    fail_put       image name: PUT on it fails (task FAILED)
    down_after_puts n: after n successful PUTs every API call answers 503
    etag_race_once image name: the first PUT on it gets 412 (someone else changed it)
    auth           401 or 403: every API call answers with it
    no_api         "clusters" | "subnets" | ...: that list answers 404 (API not installed)
    no_category_create true: POST categories answers 403

STATE_FILE may also hold "clusters" and "subnets"; without them there is one cluster
"cluster-01" and one subnet "build-subnet" on it, the names the tests' var files use.

POST /mock/images {"name": ...} adds an untagged image, as a Packer build would.
Plain HTTP on 127.0.0.1 only. Not a model of Prism beyond what the tests need.
"""
import json
import re
import sys
import threading
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

PORT = int(sys.argv[1])
STATE_FILE = sys.argv[2]
LOCK = threading.Lock()
with open(STATE_FILE, encoding="utf-8") as f:
    STATE = json.load(f)
STATE.setdefault("categories", [])
STATE.setdefault("images", [])
if "clusters" not in STATE:
    STATE["clusters"] = [{"extId": str(uuid.uuid4()), "name": "cluster-01"}]
if "subnets" not in STATE:
    STATE["subnets"] = [{"extId": str(uuid.uuid4()), "name": "build-subnet",
                         "clusterReference": STATE["clusters"][0]["extId"]}]
FAULTS = {}
TASKS = {}
PUTS = {"count": 0}
CAT = "/api/prism/v4.0/config/categories"
IMG = "/api/vmm/v4.0/content/images"
TASK = "/api/prism/v4.0/config/tasks/"
LISTS = {"/api/clustermgmt/v4.0/config/clusters": "clusters", "/api/networking/v4.0/config/subnets": "subnets"}


def save():
    with open(STATE_FILE, "w", encoding="utf-8") as f:
        json.dump(STATE, f, indent=1)


def etag(img):
    return 'W/"%s-%d"' % (img["extId"], img.get("_rev", 0))


def odata_filter(items, expr):
    """Supports what the tool sends: key eq 'x' [and value eq 'y']."""
    if not expr:
        return items
    terms = re.findall(r"(\w+) eq '((?:[^']|'')*)'", expr)
    if not terms:
        raise ValueError("unsupported $filter: " + expr)
    return [i for i in items if all(str(i.get(k)) == v.replace("''", "'") for k, v in terms)]


def page(items, q):
    limit = int(q.get("$limit", ["50"])[0])
    pg = int(q.get("$page", ["0"])[0])
    if limit > 100:
        raise ValueError("$limit above 100")
    return items[pg * limit:(pg + 1) * limit], len(items)


def public(img):
    return {k: v for k, v in img.items() if not k.startswith("_")}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body=None, headers=None):
        data = json.dumps(body if body is not None else {}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def error(self, code, msg):
        self.reply(code, {"data": {"error": [{"message": msg, "code": "MOCK-%d" % code}]}})

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def authorized(self):
        if self.headers.get("X-ntnx-api-key") or self.headers.get("Authorization"):
            return True
        self.error(401, "no credentials")
        return False

    def down(self):
        n = FAULTS.get("down_after_puts")
        return n is not None and PUTS["count"] >= n

    def route(self, method):
        url = urlparse(self.path)
        path, q = unquote(url.path), parse_qs(url.query)
        if path == "/mock/faults" and method == "POST":
            FAULTS.clear()
            FAULTS.update(self.body())
            PUTS["count"] = 0
            return self.reply(200, FAULTS)
        if path == "/mock/state":
            return self.reply(200, STATE)
        if path == "/mock/images" and method == "POST":
            # What Packer's publish step would do: a new, untagged image.
            # Packer publishes from the builder VM's disk. Prism reports that source with a
            # vmExtId, which its own update schema then refuses (put_image).
            img = {"extId": str(uuid.uuid4()), "name": self.body()["name"], "createTime": stamp(),
                   "categoryExtIds": [],
                   "source": {"$objectType": "vmm.v4.content.VmDiskSource", "extId": str(uuid.uuid4()),
                              "vmExtId": str(uuid.uuid4())}}
            STATE["images"].append(img)
            save()
            return self.reply(201, img)
        if not self.authorized():
            return None
        if FAULTS.get("auth"):
            return self.error(int(FAULTS["auth"]), "mock: auth fault")
        if self.down():
            return self.error(503, "mock: service down")
        if method in ("POST", "PUT", "DELETE") and not self.headers.get("Ntnx-Request-Id"):
            return self.error(400, "Ntnx-Request-Id header missing")
        try:
            return self.dispatch(method, path, q)
        except ValueError as e:
            return self.error(400, str(e))

    def dispatch(self, method, path, q):
        name = LISTS.get(path) or {CAT: "categories", IMG: "images"}.get(path)
        if name and name == FAULTS.get("no_api"):
            return self.error(404, "mock: no such API")
        if path in LISTS and method == "GET":
            items, total = page(STATE[LISTS[path]], q)
            return self.reply(200, {"data": items, "metadata": {"totalAvailableResults": total}})
        if path == CAT and method == "POST" and FAULTS.get("no_category_create"):
            return self.error(403, "mock: may not create categories")
        if path == CAT and method == "GET":
            items, total = page(odata_filter(STATE["categories"], q.get("$filter", [""])[0]), q)
            return self.reply(200, {"data": items, "metadata": {"totalAvailableResults": total}})
        if path == CAT and method == "POST":
            b = self.body()
            if any(c["key"] == b.get("key") and c["value"] == b.get("value") for c in STATE["categories"]):
                return self.error(409, "category already exists")
            cat = {"extId": str(uuid.uuid4()), "key": b["key"], "value": b["value"],
                   "description": b.get("description", "")}
            STATE["categories"].append(cat)
            save()
            return self.reply(201, {"data": cat})
        if path == IMG and method == "GET":
            items, total = page([public(i) for i in STATE["images"]], q)
            return self.reply(200, {"data": items, "metadata": {"totalAvailableResults": total}})
        m = re.fullmatch(IMG + r"/([^/]+)", path)
        if m:
            img = next((i for i in STATE["images"] if i["extId"] == m.group(1)), None)
            if img is None:
                return self.error(404, "image not found")
            if method == "GET":
                return self.reply(200, {"data": public(img)}, {"ETag": etag(img)})
            if self.headers.get("If-Match") != etag(img):
                return self.error(412, "ETag mismatch")
            if method == "PUT":
                return self.put_image(img)
            if method == "DELETE":
                STATE["images"].remove(img)
                save()
                return self.task("SUCCEEDED")
        if path.startswith(TASK) and method == "GET":
            t = TASKS.get(path[len(TASK):])
            if t is None:
                return self.error(404, "task not found")
            return self.reply(200, {"data": t})
        return self.error(404, "mock: no route %s %s" % (method, path))

    def put_image(self, img):
        b = self.body()
        if FAULTS.get("etag_race_once") == img["name"]:
            FAULTS.pop("etag_race_once")
            img["_rev"] = img.get("_rev", 0) + 1
            return self.error(412, "ETag mismatch (mock race)")
        if b.get("name") != img["name"] or b.get("extId", img["extId"]) != img["extId"]:
            return self.error(400, "PUT body does not match the image")
        extra = sorted(set((b.get("source") or {}).keys()) - {"$objectType", "extId", "url",
                                                              "shouldAllowInsecureUrl", "basicAuth", "key"})
        if extra:
            return self.error(400, "Field source : Object instance has properties which are not allowed by the schema: %s"
                              % json.dumps(extra))
        if FAULTS.get("fail_put") == img["name"]:
            return self.task("FAILED")
        cats = b.get("categoryExtIds") or []
        known = {c["extId"] for c in STATE["categories"]}
        if not set(cats) <= known:
            return self.error(400, "unknown category extId")
        img["categoryExtIds"] = cats
        img["_rev"] = img.get("_rev", 0) + 1
        PUTS["count"] += 1
        save()
        return self.task("SUCCEEDED")

    def task(self, status):
        tid = "ZXJnb24=:" + str(uuid.uuid4())
        t = {"extId": tid, "status": status}
        if status == "FAILED":
            t["errorMessages"] = [{"message": "mock: task failed"}]
        TASKS[tid] = t
        return self.reply(202, {"data": {"extId": tid, "$objectType": "prism.v4.config.TaskReference"}})

    def handle_any(self, method):
        with LOCK:
            self.route(method)

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PUT(self):
        self.handle_any("PUT")

    def do_DELETE(self):
        self.handle_any("DELETE")


def stamp():
    return datetime.now(timezone.utc).isoformat()


if __name__ == "__main__":
    for i in STATE["images"]:
        i.setdefault("extId", str(uuid.uuid4()))
        i.setdefault("createTime", stamp())
        i.setdefault("categoryExtIds", [])
    save()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
