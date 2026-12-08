#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0 AND BSD-2-Clause
# SPDX-FileCopyrightText: 2026 Daniel Gardiner d/b/a FractalSQLabs

"""Engine-agnostic probe for the MCP cancel scoping.

The in-flight and cancelled registries are keyed by the flight key -- the
client key and the request id together -- because request ids are the
client's own and two clients may well use the same one. A cancel must reach
only the call the cancelling client made.

The probe stands up one HTTP server with a per-client credential policy
naming two clients, "alpha" and "beta", and drives both over it. The two
are separate identities, so they share the server's registry but not an
identity -- which is exactly the case the flight key must separate.

The probe needs no engine, no plugin and no timing, so it runs everywhere:

  1. Beta cancels a request id that alpha is not using. Alpha's NEXT call
     with that id must not be cancelled: the cancel is recorded, but under
     beta's flight key, so it cannot reach alpha's call.

     This is the whole property, and it is what the keying fixes: keyed by
     the request id alone, beta's cancel would sit in the registry and
     alpha's next call with that id would be refused as cancelled.

  2. The other way round: alpha's cancel must not reach beta's call with
     the same request id.

  3. A cancel leaves the cancelling client's calls under OTHER request ids
     alone.

What the probe does not assert is that a cancel reaches its own client's
call: the hosts differ there. Some record a mark for an id that is not in
flight, so the next call under that id is cancelled; others drop the mark
outright, and only a cancel that lands on a call already in flight reaches
it. Each host's own cancel phase covers the mechanism it implements.

Environment:
  MCP_SERVER_EXE   the server binary just built        (required)
  MCP_SERVER_CWD   the server process's working dir    (default: the exe's dir)

Zero dependencies beyond the stdlib.
"""

from __future__ import annotations

import hashlib
import http.client as httpc
import json
import os
import socket
import subprocess
import sys
import tempfile


def _free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def _post(port: int, token: str, body: dict, timeout: float = 30.0):
    """One HTTP request; returns the parsed JSON body, or None.

    The modern protocol era carries its revision in the header AND in the
    body's _meta, names its method in the Mcp-Method header, and names what
    it addresses in the Mcp-Name header where the method addresses something
    by name. The server refuses a request where any of those disagree with
    the body, so the probe sends them all.
    """
    path = os.environ.get("FSQL_MCP_HTTP_PATH", "/mcp")
    body = dict(body)
    body["_meta"] = {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}
    method = body.get("method", "")
    headers = {"Authorization": "Bearer " + token,
               "Content-Type": "application/json",
               "MCP-Protocol-Version": "2026-07-28",
               "Mcp-Method": method}
    params = body.get("params") or {}
    if method in ("tools/call", "prompts/get") and isinstance(params, dict) and "name" in params:
        headers["Mcp-Name"] = params["name"]
    elif method == "resources/read" and isinstance(params, dict) and "uri" in params:
        headers["Mcp-Name"] = params["uri"]
    c = httpc.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        payload = json.dumps(body).encode()
        c.request("POST", path, payload, headers)
        resp = c.getresponse()
        data = resp.read()
        if not data:
            return None
        try:
            return json.loads(data)
        except ValueError:
            return None
    finally:
        c.close()


def _write_policy(path: str, tokens: dict) -> None:
    """A per-client credential policy naming each token."""
    entries = []
    for name, tok in tokens.items():
        entries.append({
            "name": name,
            "sha256": hashlib.sha256(tok.encode()).hexdigest(),
            "tools": "*",
        })
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"tokens": entries}, fh)


def _version_call(port: int, token: str, request_id: str):
    """A call to fractal_version: it needs no engine, no plugin and no
    database, so it answers at once and the probe's timing is irrelevant."""
    return _post(port, token, {"jsonrpc": "2.0", "id": request_id, "method": "tools/call",
                                "params": {"name": "fractal_version", "arguments": {}}},
                 timeout=30.0)


def _is_cancelled(response) -> bool:
    """True when the answer says the call was cancelled."""
    if response is None:
        return False
    text = json.dumps(response).lower()
    return "cancel" in text


def _not_cancelled(response) -> bool:
    """True when the answer does not say the call was cancelled.

    The tool the probe calls may fail for a reason of its own -- a host
    with no engine answers a connectivity error, which is still an answer,
    and the scoping property is about the cancel, not about the tool
    succeeding. So the assertion is that the answer is NOT a cancellation.
    """
    if response is None:
        return False
    return "cancel" not in json.dumps(response).lower()


def _run(exe: str, cwd: str, check):
    """The probe.

    check(label, cond) is the host's own two-argument checker: the detail
    goes into the label, so a failure prints what was seen.
    """
    def _ck(label, cond, detail=""):
        if cond:
            return check(label, True)
        return check(label + (" -- " + str(detail)[:200] if detail else ""), False)

    fails = 0
    port = _free_port()
    alpha_tok = "cancel-scope-alpha-token"
    beta_tok = "cancel-scope-beta-token"

    tmp = tempfile.mkdtemp(prefix="fractalsql-cancel-scope-")
    policy = os.path.join(tmp, "policy.json")
    _write_policy(policy, {"alpha": alpha_tok, "beta": beta_tok})

    env = dict(os.environ)
    env["FSQL_MCP_TOKEN_POLICY_FILE"] = policy
    env["FSQL_MCP_HTTP_PORT"] = str(port)
    env.pop("FSQL_MCP_AUTH_TOKEN", None)
    env.pop("FSQL_MCP_AUTH_TOKEN_FILE", None)
    env.pop("FSQL_MCP_EXPECT_VERSION", None)

    # Each host's own settings, when the caller has not set them. The probe
    # only needs the server to come up and answer; the tool it calls does not
    # reach an engine.
    if "DRUID_URL" not in env:
        env["DRUID_URL"] = "http://127.0.0.1:1"
        env.setdefault("DRUID_TIMEOUT_MS", "1500")

    p = subprocess.Popen([exe, "--http", str(port)], stdin=subprocess.PIPE,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         env=env, cwd=cwd)
    try:
        ready = False
        for _ in range(100):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                    ready = True
                    break
            except OSError:
                import time
                time.sleep(0.1)
        if not ready:
            fails += _ck("cancel scope: the server did not start", False, "")
            return fails

        # Both clients initialize, so both have an identity.
        for tok in (alpha_tok, beta_tok):
            r = _post(port, tok, {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                   "params": {"protocolVersion": "2025-06-18",
                                              "capabilities": {},
                                              "clientInfo": {"name": "cancel-scope", "version": "0"}}})
            if not r or "result" not in r:
                fails += _ck("cancel scope: a client could not initialize", False,
                             json.dumps(r)[:200] if r else "no answer")
                return fails

        # ---- 1. a cancel from beta must not reach alpha's next call.
        # The id is one neither client is using at the moment of the cancel:
        # the mark is recorded, but under beta's flight key.
        #
        # This is the property the keying fixes. On a host whose registry
        # holds every client (sqlite), the request id alone was the key, so
        # beta's mark would cancel alpha's next call with that id. On a host
        # whose registry is per-credential (the others) the ids never met,
        # and the flight key keeps it that way without relying on it.
        foreign_id = "foreign-request-id"
        _post(port, beta_tok, {"jsonrpc": "2.0", "method": "notifications/cancelled",
                                "params": {"requestId": foreign_id}}, timeout=15.0)
        r = _version_call(port, alpha_tok, foreign_id)
        fails += _ck("cancel scope: a cancel from another client does not "
                     "cancel this client's call with the same request id",
                     _not_cancelled(r), json.dumps(r)[:300] if r else "no answer")

        # ---- 2. the other way round: alpha's cancel must not reach beta.
        own_id = "own-request-id"
        _post(port, alpha_tok, {"jsonrpc": "2.0", "method": "notifications/cancelled",
                                "params": {"requestId": own_id}}, timeout=15.0)
        r2 = _version_call(port, beta_tok, own_id)
        fails += _ck("cancel scope: a cancel from one client does not cancel "
                     "another client's call with the same request id",
                     _not_cancelled(r2), json.dumps(r2)[:300] if r2 else "no answer")

        # ---- 3. a cancel leaves the client's OTHER calls alone.
        # The cancelling client's own mark is scoped to its own request id,
        # so a call under a different id is unaffected.
        other_id = "unrelated-request-id"
        r3 = _version_call(port, alpha_tok, other_id)
        fails += _ck("cancel scope: a cancel does not affect the client's calls "
                     "under other request ids",
                     _not_cancelled(r3), json.dumps(r3)[:300] if r3 else "no answer")
    finally:
        try:
            p.terminate()
            p.wait(timeout=10)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass
        try:
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)
        except Exception:
            pass
    return fails


def run(check):
    """Called by the host's own smoke gate: check(label, cond)."""
    exe = os.environ.get("MCP_SERVER_EXE", "")
    if not exe or not os.path.isfile(exe):
        print("SKIP cancel scope probe (MCP_SERVER_EXE not set)")
        return 0
    cwd = os.environ.get("MCP_SERVER_CWD") or os.path.dirname(os.path.abspath(exe))
    return _run(exe, cwd, check)


if __name__ == "__main__":
    # Standalone: the server binary as the first argument, the way druid's
    # own MCP tests take it. The C++ hosts call run() from their smoke
    # driver instead, so the binary arrives in MCP_SERVER_EXE.
    argv = sys.argv[1:]
    if argv:
        os.environ["MCP_SERVER_EXE"] = os.path.abspath(argv[0])
    _fails = 0

    def _check(label, cond):
        global _fails
        print(("PASS " if cond else "FAIL ") + label)
        if not cond:
            _fails += 1
        return 0 if cond else 1

    run(_check)
    sys.exit(1 if _fails else 0)
