#!/usr/bin/env python3
"""Generates the example Grafana dashboard in examples/grafana/ from the voxkube_* operator metrics.

Edit this file, not the generated JSON/YAML, then run: python3 hack/gen-grafana-dashboard.py
"""
import json
import os

OUT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "examples", "grafana"))
DS = {"type": "prometheus", "uid": "${datasource}"}
SEL = 'cluster=~"$cluster", role=~"$role"'
CTRL = 'controller=~"voxcluster|voxnode|voxdiscovery"'
panels = []
pid = [0]
def nid():
    pid[0] += 1
    return pid[0]
def row(title, y):
    panels.append({"type": "row", "title": title, "id": nid(), "collapsed": False,
                   "gridPos": {"h": 1, "w": 24, "x": 0, "y": y}, "panels": []})
def target(expr, ref="A", legend=None, instant=False, table=False):
    t = {"datasource": DS, "expr": expr, "refId": ref}
    if legend: t["legendFormat"] = legend
    if instant: t["instant"] = True; t["range"] = False
    if table: t["format"] = "table"
    return t
def stat(title, expr, x, y, w=4, unit="none", steps=None, desc="", decimals=None):
    p = {"type": "stat", "title": title, "id": nid(), "datasource": DS, "description": desc,
         "gridPos": {"h": 4, "w": w, "x": x, "y": y},
         "targets": [target(expr, instant=True)],
         "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                     "colorMode": "background", "graphMode": "none", "textMode": "value", "justifyMode": "center"},
         "fieldConfig": {"defaults": {"unit": unit, "noValue": "0",
                         "thresholds": {"mode": "absolute", "steps": steps or [{"color": "green", "value": None}]}},
                         "overrides": []}}
    if decimals is not None: p["fieldConfig"]["defaults"]["decimals"] = decimals
    panels.append(p)
def timeseries(title, targets, x, y, w, h=8, unit="none", desc="", stack=False):
    panels.append({"type": "timeseries", "title": title, "id": nid(), "datasource": DS, "description": desc,
        "gridPos": {"h": h, "w": w, "x": x, "y": y}, "targets": targets,
        "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull", "max"]},
                    "tooltip": {"mode": "multi", "sort": "desc"}},
        "fieldConfig": {"defaults": {"unit": unit, "custom": {"fillOpacity": 15, "lineWidth": 1,
            "stacking": {"mode": "normal" if stack else "none"}, "drawStyle": "line", "showPoints": "never"}},
            "overrides": []}})
def table(title, targets, x, y, w, h, transformations, defaults=None, overrides=None, desc="", sort=None):
    p = {"type": "table", "title": title, "id": nid(), "datasource": DS, "description": desc,
         "gridPos": {"h": h, "w": w, "x": x, "y": y}, "targets": targets,
         "transformations": transformations,
         "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False, "reducer": ["sum"]}},
         "fieldConfig": {"defaults": defaults or {}, "overrides": overrides or []}}
    if sort: p["options"]["sortBy"] = sort
    panels.append(p)
def unit_override(name, unit, steps=None, mappings=None, cell="color-background"):
    props = [{"id": "unit", "value": unit}]
    if steps:
        props += [{"id": "thresholds", "value": {"mode": "absolute", "steps": steps}},
                  {"id": "custom.cellOptions", "value": {"type": cell}}]
    if mappings: props.append({"id": "mappings", "value": mappings})
    return {"matcher": {"id": "byName", "options": name}, "properties": props}

EXPIRY_STEPS = [{"color": "red", "value": None}, {"color": "orange", "value": 7 * 86400},
                {"color": "yellow", "value": 30 * 86400}, {"color": "green", "value": 90 * 86400}]
HIDE = ["Time", "__name__", "job", "instance", "endpoint", "pod", "service", "namespace", "exported_namespace",
        "container", "prometheus", "state", "voxnode"]

y = 0
row("Overview", y); y += 1
stat("Active nodes", f'count(voxkube_node_active{{{SEL}}} == 1) or vector(0)', 0, y,
     desc="VoxNodes in state Active.", steps=[{"color": "blue", "value": None}])
stat("Last run failed", f'sum(voxkube_node_last_report_failed{{{SEL}, alerts!="false"}}) or vector(0)', 4, y,
     desc="Active nodes whose latest Puppet report has status failed. Muted nodes (monitoring.voxkube.io/alerts=false) are left out.",
     steps=[{"color": "green", "value": None}, {"color": "red", "value": 1}])
stat("Not checked in", f'count((time() - voxkube_node_last_seen_timestamp_seconds{{{SEL}, alerts!="false"}}) > $stale) or vector(0)', 8, y,
     desc="Active nodes with no report, facts or catalog in OpenVox DB for longer than the 'Stale after' setting. Muted nodes are left out.",
     steps=[{"color": "green", "value": None}, {"color": "orange", "value": 1}])
stat("Never checked in",
     f'count((voxkube_node_active{{{SEL}}} == 1) unless on(cluster, certname) voxkube_node_last_seen_timestamp_seconds) or vector(0)', 12, y,
     desc="Active VoxNodes that OpenVox DB has never seen: new machines that haven't run yet, or a certname typo.",
     steps=[{"color": "green", "value": None}, {"color": "yellow", "value": 1}])
stat("Next agent cert expiry", f'min(voxkube_node_certificate_expiry_timestamp_seconds{{{SEL}}}) - time()', 16, y,
     unit="s", steps=EXPIRY_STEPS, desc="Time until the first agent certificate expires.")
stat("CA certificate expires in", 'min(voxkube_ca_certificate_expiry_timestamp_seconds{cluster=~"$cluster"}) - time()', 20, y,
     unit="s", steps=[{"color": "red", "value": None}, {"color": "orange", "value": 90 * 86400},
                      {"color": "yellow", "value": 365 * 86400}, {"color": "green", "value": 2 * 365 * 86400}],
     desc="Time until the CA certificate expires. Plan the extension at least a year ahead.")
y += 4

row("By role", y); y += 1
zero = f'(count by (role) (voxkube_node_active{{{SEL}}} == 1) * 0)'
table("Nodes per role", [
    target(f'count by (role) (voxkube_node_active{{{SEL}}} == 1)', "A", instant=True, table=True),
    target(f'sum by (role) (voxkube_node_last_report_failed{{{SEL}, alerts!="false"}}) or {zero}', "B", instant=True, table=True),
    target(f'count by (role) ((time() - voxkube_node_last_seen_timestamp_seconds{{{SEL}, alerts!="false"}}) > $stale) or {zero}', "C", instant=True, table=True),
    target(f'count by (role) ((voxkube_node_active{{{SEL}}} == 1) unless on(cluster, certname) voxkube_node_last_seen_timestamp_seconds) or {zero}', "D", instant=True, table=True),
], 0, y, 10, 9,
    [{"id": "merge", "options": {}},
     {"id": "organize", "options": {"excludeByName": {"Time": True},
        "renameByName": {"role": "Role", "Value #A": "Active", "Value #B": "Failed", "Value #C": "Not checked in", "Value #D": "Never seen"}}}],
    overrides=[
        unit_override("Failed", "none", [{"color": "transparent", "value": None}, {"color": "red", "value": 1}]),
        unit_override("Not checked in", "none", [{"color": "transparent", "value": None}, {"color": "orange", "value": 1}]),
        unit_override("Never seen", "none", [{"color": "transparent", "value": None}, {"color": "yellow", "value": 1}]),
        {"matcher": {"id": "byName", "options": "Role"}, "properties": [{"id": "mappings", "value": [
            {"type": "value", "options": {"": {"text": "(no role)"}}}]}]},
    ],
    desc="Active nodes per Puppet role (VoxNode status.role). Failed and Not checked in leave out muted nodes.",
    sort=[{"displayName": "Failed", "desc": True}])
timeseries("Failed runs by role", [target(f'sum by (role) (voxkube_node_last_report_failed{{{SEL}, alerts!="false"}}) > 0', legend="{{role}}")],
           10, y, 7, 9, desc="Nodes whose latest report failed, per role.", stack=True)
timeseries("Not checked in by role", [target(f'count by (role) ((time() - voxkube_node_last_seen_timestamp_seconds{{{SEL}, alerts!="false"}}) > $stale)', legend="{{role}}")],
           17, y, 7, 9, desc="Nodes not seen in OpenVox DB for longer than 'Stale after', per role.", stack=True)
y += 9

row("Nodes", y); y += 1
table("All nodes", [
    # "* 1" drops __name__ on every query: Merge only joins rows whose labels are identical.
    target(f'(voxkube_node_active{{{SEL}}} == 1) * 1', "A", instant=True, table=True),
    target(f'time() - voxkube_node_last_seen_timestamp_seconds{{{SEL}}}', "B", instant=True, table=True),
    target(f'voxkube_node_last_report_failed{{{SEL}}} * 1', "C", instant=True, table=True),
    target(f'voxkube_node_certificate_expiry_timestamp_seconds{{{SEL}}} - time()', "D", instant=True, table=True),
], 0, y, 24, 12,
    [{"id": "merge", "options": {}},
     {"id": "organize", "options": {"excludeByName": dict({k: True for k in HIDE}, **{"Value #A": True}),
        "indexByName": {"certname": 0, "role": 1, "cluster": 2, "Value #C": 3, "Value #B": 4, "Value #D": 5},
        "renameByName": {"certname": "Certname", "role": "Role", "cluster": "VoxCluster", "alerts": "Alerts",
                         "Value #B": "Last seen", "Value #C": "Last run", "Value #D": "Certificate expires in"}}}],
    defaults={"custom": {"filterable": True}},
    overrides=[
        unit_override("Last seen", "s", [{"color": "green", "value": None}, {"color": "orange", "value": 3600},
                                         {"color": "red", "value": 86400}], cell="color-text"),
        unit_override("Last run", "none", [{"color": "green", "value": None}, {"color": "red", "value": 1}],
                      mappings=[{"type": "value", "options": {"0": {"text": "OK"}, "1": {"text": "Failed"}}}]),
        unit_override("Certificate expires in", "s", EXPIRY_STEPS, cell="color-text"),
        {"matcher": {"id": "byName", "options": "Alerts"}, "properties": [{"id": "mappings", "value": [
            {"type": "value", "options": {"false": {"text": "muted", "color": "text"}, "": {"text": "on"}}}]}]},
    ],
    desc="Every Active VoxNode. Empty Last seen means OpenVox DB has never seen the machine. Use the column filters to narrow down.",
    sort=[{"displayName": "Last run", "desc": True}])
y += 12

row("Certificates", y); y += 1
table("Cluster certificates", [target(
    'sum by (cluster, item) ('
    'label_replace(voxkube_ca_certificate_expiry_timestamp_seconds{cluster=~"$cluster"}, "item", "CA certificate", "", "")'
    ' or label_replace(voxkube_service_certificate_expiry_timestamp_seconds{cluster=~"$cluster"}, "item", "$1 service certificate", "component", "(.*)")'
    ' or label_replace(voxkube_discovery_scraper_certificate_expiry_timestamp_seconds{cluster=~"$cluster"}, "item", "scraper certificate ($1)", "discovery", "(.*)")'
    ' or label_replace(voxkube_crl_next_update_timestamp_seconds{cluster=~"$cluster"}, "item", "CRL next update", "", "")'
    ') - time()', instant=True, table=True)],
    0, y, 12, 9,
    [{"id": "organize", "options": {"excludeByName": {"Time": True},
        "renameByName": {"cluster": "VoxCluster", "item": "Certificate", "Value": "Expires in"}}}],
    overrides=[unit_override("Expires in", "s", EXPIRY_STEPS, cell="color-text")],
    desc="The operator renews service and scraper certificates 30 days before expiry: anything under 30 days means renewal is stuck.",
    sort=[{"displayName": "Expires in", "desc": False}])
table("Agent certificates expiring first", [target(
    f'bottomk(15, voxkube_node_certificate_expiry_timestamp_seconds{{{SEL}}} - time())', instant=True, table=True)],
    12, y, 12, 9,
    [{"id": "organize", "options": {"excludeByName": dict({k: True for k in HIDE}, **{"alerts": True}),
        "renameByName": {"certname": "Certname", "role": "Role", "cluster": "VoxCluster", "Value": "Expires in"}}}],
    overrides=[unit_override("Expires in", "s", EXPIRY_STEPS, cell="color-text")],
    desc="The 15 agent certificates that expire first.",
    sort=[{"displayName": "Expires in", "desc": False}])
y += 9

row("Operator", y); y += 1
timeseries("Reconciles per second", [target(f'sum by (controller, result) (rate(controller_runtime_reconcile_total{{{CTRL}}}[5m]))',
           legend="{{controller}} {{result}}")], 0, y, 8, unit="ops",
           desc="controller-runtime reconciles by controller and result. VoxNodes requeue every few minutes, so voxnode dominates.")
timeseries("Reconcile errors", [target(f'sum by (controller) (increase(controller_runtime_reconcile_errors_total{{{CTRL}}}[10m]))',
           legend="{{controller}}")], 8, y, 8,
           desc="Errors in the last 10 minutes. The reason is in the object's Ready condition and the operator log.")
timeseries("Reconcile time p95 / work queue", [
    target(f'histogram_quantile(0.95, sum by (controller, le) (rate(controller_runtime_reconcile_time_seconds_bucket{{{CTRL}}}[5m])))', "A", legend="p95 {{controller}}"),
    target('sum by (name) (workqueue_depth{name=~"voxcluster|voxnode|voxdiscovery"})', "B", legend="queue {{name}}")],
    16, y, 8, desc="95th percentile reconcile duration (seconds) and queued items. A queue that keeps growing means the operator can't keep up.")
panels[-1]["fieldConfig"]["overrides"] = [
    {"matcher": {"id": "byFrameRefID", "options": "A"}, "properties": [{"id": "unit", "value": "s"}]},
    {"matcher": {"id": "byFrameRefID", "options": "B"}, "properties": [{"id": "unit", "value": "none"}, {"id": "custom.axisPlacement", "value": "right"}]}]
y += 8

dash = {
  "title": "VoxKube / OpenVox", "uid": "voxkube-overview", "editable": True, "schemaVersion": 39,
  "tags": ["voxkube", "openvox", "puppet"], "timezone": "browser", "refresh": "1m",
  "time": {"from": "now-24h", "to": "now"}, "graphTooltip": 1,
  "description": "Puppet-managed machines, certificates and operator health from the voxkube-operator metrics.",
  "links": [{"title": "VoxKube docs: metrics", "type": "link", "url": "https://voxkube.io/docs.html#operator-metrics", "targetBlank": True}],
  "templating": {"list": [
    {"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {}, "hide": 0},
    {"name": "cluster", "label": "VoxCluster", "type": "query", "datasource": DS,
     "query": {"query": "label_values(voxkube_node_active, cluster)", "refId": "cluster"},
     "definition": "label_values(voxkube_node_active, cluster)", "refresh": 2, "multi": True, "includeAll": True,
     "allValue": ".*", "current": {"text": "All", "value": "$__all"}, "sort": 1},
    {"name": "role", "label": "Role", "type": "query", "datasource": DS,
     "query": {"query": 'label_values(voxkube_node_active{cluster=~"$cluster"}, role)', "refId": "role"},
     "definition": 'label_values(voxkube_node_active{cluster=~"$cluster"}, role)', "refresh": 2, "multi": True,
     "includeAll": True, "allValue": ".*", "current": {"text": "All", "value": "$__all"}, "sort": 1},
    {"name": "stale", "label": "Stale after", "type": "custom", "query": "30m : 1800,1h : 3600,2h : 7200,6h : 21600,1d : 86400",
     "current": {"text": "1h", "value": "3600"}, "options": [], "hide": 0},
  ]},
  "annotations": {"list": []},
  "panels": panels,
}
json.dump(dash, open(OUT + "/voxkube-dashboard.json", "w"), indent=2)
cr = """apiVersion: grafana.integreatly.org/v1beta1
kind: GrafanaDashboard
metadata:
  name: voxkube-overview
  namespace: grafana            # the namespace of your Grafana instance
spec:
  instanceSelector:
    matchLabels:
      dashboards: grafana       # match the labels on your Grafana CR
  folder: OpenVox
  resyncPeriod: 10m
  json: |
""" + "\n".join("    " + l for l in json.dumps(dash, indent=2).splitlines()) + "\n"
open(OUT + "/voxkube-grafanadashboard.yaml", "w").write(cr)
print(len(panels), "panels written to", OUT)
