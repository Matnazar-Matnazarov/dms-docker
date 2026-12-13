//! dms-docker: a small Docker Engine client for the DMS Docker widget.
//!
//! Talks HTTP/1.0 straight to the Engine's unix socket (no `docker` CLI per refresh).
//!
//!   dms-docker watch              JSON snapshot line now and after every container event
//!   dms-docker snapshot           one JSON snapshot
//!   dms-docker stats              {"<id>": {"cpu": %, "mem": bytes, "limit": bytes}} for running containers
//!   dms-docker <action> <id>...   start | stop | restart | pause | unpause | kill | rm

use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{env, process, thread};

const API: &str = "/v1.41";

/// Events that change what the widget shows. Without a filter every healthcheck sends
/// `exec_create`, `exec_start` and `exec_die`, and each one would rebuild the panel.
const EVENTS: [&str; 11] = ["create", "destroy", "die", "health_status", "oom", "pause", "rename", "restart", "start", "stop", "unpause"];

/// `/events` with the filters as URL-encoded JSON.
fn events_path() -> String {
    let filters = json!({ "type": ["container"], "event": EVENTS }).to_string();
    let encoded: String = filters.bytes().map(|b| if b.is_ascii_alphanumeric() || b == b'_' { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
    format!("/events?filters={encoded}")
}

fn socket_path() -> String {
    match env::var("DOCKER_HOST") {
        Ok(h) if h.starts_with("unix://") => h.trim_start_matches("unix://").to_string(),
        _ => "/var/run/docker.sock".to_string(),
    }
}

fn connect(timeout: Option<Duration>) -> Result<UnixStream, String> {
    let s = UnixStream::connect(socket_path()).map_err(|e| format!("docker socket: {e}"))?;
    s.set_read_timeout(timeout).ok();
    Ok(s)
}

fn write_request(s: &mut UnixStream, method: &str, path: &str) -> Result<(), String> {
    // HTTP/1.0: the engine answers without chunked encoding and closes at the end.
    let req = format!("{method} {API}{path} HTTP/1.0\r\nHost: docker\r\nContent-Length: 0\r\n\r\n");
    s.write_all(req.as_bytes()).map_err(|e| e.to_string())
}

/// Split a raw HTTP response into (status, body).
fn parse_response(raw: &[u8]) -> Result<(u16, &[u8]), String> {
    let end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or("malformed response")?;
    let head = std::str::from_utf8(&raw[..end]).map_err(|_| "malformed header")?;
    let status = head
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .ok_or("malformed status line")?;
    Ok((status, &raw[end + 4..]))
}

fn call(method: &str, path: &str) -> Result<(u16, Value), String> {
    let mut s = connect(Some(Duration::from_secs(60)))?;
    write_request(&mut s, method, path)?;
    let mut raw = Vec::new();
    s.read_to_end(&mut raw).map_err(|e| e.to_string())?;
    let (status, body) = parse_response(&raw)?;
    let v = if body.iter().all(u8::is_ascii_whitespace) {
        Value::Null
    } else {
        serde_json::from_slice(body).unwrap_or_else(|_| json!({ "message": String::from_utf8_lossy(body).trim() }))
    };
    Ok((status, v))
}

fn format_port(p: &Value) -> Option<String> {
    let private = p.get("PrivatePort")?.as_u64()?;
    let proto = p.get("Type").and_then(Value::as_str).unwrap_or("tcp");
    Some(match p.get("PublicPort").and_then(Value::as_u64) {
        Some(public) => format!("{public}→{private}/{proto}"),
        None => format!("{private}/{proto}"),
    })
}

fn health(status: &str) -> &'static str {
    if status.contains("(unhealthy)") {
        "unhealthy"
    } else if status.contains("(healthy)") {
        "healthy"
    } else if status.contains("(health: starting)") {
        "starting"
    } else {
        ""
    }
}

fn compact(c: &Value) -> Value {
    let s = |k: &str| c.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let label = |k: &str| {
        c.get("Labels")
            .and_then(|l| l.get(k))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let mut ports: Vec<String> = c
        .get("Ports")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(format_port).collect())
        .unwrap_or_default();
    ports.sort();
    ports.dedup(); // IPv4 and IPv6 bindings repeat the same mapping
    let id = s("Id");
    let name = c
        .get("Names")
        .and_then(|n| n.get(0))
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim_start_matches('/')
        .to_string();
    let status = s("Status");
    json!({
        "id": &id[..id.len().min(12)],
        "name": name,
        "image": s("Image"),
        "state": s("State"),
        "status": status,
        "health": health(&status),
        "created": c.get("Created").and_then(Value::as_i64).unwrap_or(0),
        "ports": ports,
        "project": label("com.docker.compose.project"),
        "service": label("com.docker.compose.service"),
        "workdir": label("com.docker.compose.project.working_dir"),
        "configFiles": label("com.docker.compose.project.config_files"),
    })
}

fn snapshot() -> Value {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    match call("GET", "/containers/json?all=1") {
        Ok((200, Value::Array(list))) => {
            let containers: Vec<Value> = list.iter().map(compact).collect();
            json!({ "ok": true, "time": now, "containers": containers })
        }
        Ok((code, v)) => json!({ "ok": false, "time": now, "error": format!("{code}: {}", v["message"].as_str().unwrap_or("")) }),
        Err(e) => json!({ "ok": false, "time": now, "error": e }),
    }
}

fn print_line(v: &Value) {
    let mut out = std::io::stdout().lock();
    // A closed pipe means the widget went away: exit quietly.
    if writeln!(out, "{v}").and_then(|_| out.flush()).is_err() {
        process::exit(0);
    }
}

/// Stream container events; send a tick on every chunk. Returns when the stream ends.
fn follow_events(tx: &mpsc::Sender<()>) -> Result<(), String> {
    let mut s = connect(None)?;
    write_request(&mut s, "GET", &events_path())?;
    let mut buf = [0u8; 8192];
    let mut header_done = false;
    loop {
        let n = s.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("event stream closed".into());
        }
        if !header_done {
            header_done = true; // the first read carries the response header
            if buf[..n].windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4 >= n).unwrap_or(true) {
                continue;
            }
        }
        if tx.send(()).is_err() {
            return Ok(());
        }
    }
}

fn watch() {
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || loop {
        let _ = follow_events(&tx);
        // Engine restarted or socket missing: report and retry.
        if tx.send(()).is_err() {
            return;
        }
        thread::sleep(Duration::from_secs(3));
    });
    print_line(&snapshot());
    while rx.recv().is_ok() {
        // Debounce: compose up/down fires dozens of events at once.
        while rx.recv_timeout(Duration::from_millis(300)).is_ok() {}
        print_line(&snapshot());
    }
}

/// CPU % the same way `docker stats` computes it.
fn cpu_percent(st: &Value) -> f64 {
    let f = |p: &str| st.pointer(p).and_then(Value::as_f64).unwrap_or(0.0);
    let cpu_delta = f("/cpu_stats/cpu_usage/total_usage") - f("/precpu_stats/cpu_usage/total_usage");
    let sys_delta = f("/cpu_stats/system_cpu_usage") - f("/precpu_stats/system_cpu_usage");
    let cpus = st
        .pointer("/cpu_stats/online_cpus")
        .and_then(Value::as_f64)
        .filter(|c| *c > 0.0)
        .or_else(|| st.pointer("/cpu_stats/cpu_usage/percpu_usage").and_then(Value::as_array).map(|a| a.len() as f64))
        .unwrap_or(1.0);
    if cpu_delta > 0.0 && sys_delta > 0.0 {
        cpu_delta / sys_delta * cpus * 100.0
    } else {
        0.0
    }
}

/// Memory in use, excluding page cache (matches `docker stats`).
fn mem_used(st: &Value) -> u64 {
    let usage = st.pointer("/memory_stats/usage").and_then(Value::as_u64).unwrap_or(0);
    let cache = ["/memory_stats/stats/inactive_file", "/memory_stats/stats/total_inactive_file"]
        .iter()
        .find_map(|p| st.pointer(p).and_then(Value::as_u64))
        .unwrap_or(0);
    usage.saturating_sub(cache)
}

fn stats() -> Value {
    let ids: Vec<String> = match call("GET", "/containers/json") {
        Ok((200, Value::Array(l))) => l
            .iter()
            .filter_map(|c| c.get("Id").and_then(Value::as_str).map(|s| s[..s.len().min(12)].to_string()))
            .collect(),
        _ => return json!({}),
    };
    // stream=false waits ~1 s for a second sample; query all containers at once.
    let handles: Vec<_> = ids
        .into_iter()
        .map(|id| {
            thread::spawn(move || {
                let v = call("GET", &format!("/containers/{id}/stats?stream=false")).ok()?.1;
                let limit = v.pointer("/memory_stats/limit").and_then(Value::as_u64).unwrap_or(0);
                Some((id, json!({ "cpu": (cpu_percent(&v) * 10.0).round() / 10.0, "mem": mem_used(&v), "limit": limit })))
            })
        })
        .collect();
    let mut out = Map::new();
    for h in handles {
        if let Ok(Some((id, v))) = h.join() {
            out.insert(id, v);
        }
    }
    Value::Object(out)
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128 && id.chars().all(|c| c.is_ascii_alphanumeric() || "_.-".contains(c))
}

fn action(verb: &str, ids: &[String]) -> i32 {
    let mut rc = 0;
    for id in ids {
        if !valid_id(id) {
            eprintln!("{id}: invalid container id");
            rc = 2;
            continue;
        }
        let (method, path) = match verb {
            "rm" => ("DELETE", format!("/containers/{id}?force=1")),
            "stop" | "restart" => ("POST", format!("/containers/{id}/{verb}?t=10")),
            _ => ("POST", format!("/containers/{id}/{verb}")),
        };
        match call(method, &path) {
            Ok((code, _)) if code < 300 || code == 304 => {}
            Ok((code, v)) => {
                eprintln!("{id}: {code} {}", v["message"].as_str().unwrap_or(""));
                rc = 1;
            }
            Err(e) => {
                eprintln!("{id}: {e}");
                rc = 1;
            }
        }
    }
    rc
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("watch") => watch(),
        Some("snapshot") => print_line(&snapshot()),
        Some("stats") => print_line(&stats()),
        Some(v @ ("start" | "stop" | "restart" | "pause" | "unpause" | "kill" | "rm")) if args.len() > 1 => {
            process::exit(action(v, &args[1..]))
        }
        Some("--version") => println!("dms-docker {}", env!("CARGO_PKG_VERSION")),
        _ => {
            eprintln!("usage: dms-docker watch | snapshot | stats | <start|stop|restart|pause|unpause|kill|rm> <id>...");
            process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_response() {
        let raw = b"HTTP/1.0 204 No Content\r\nApi-Version: 1.47\r\n\r\n";
        assert_eq!(parse_response(raw).unwrap().0, 204);
        let raw = b"HTTP/1.0 200 OK\r\n\r\n[1]";
        assert_eq!(parse_response(raw).unwrap().1, b"[1]");
        assert!(parse_response(b"garbage").is_err());
    }

    #[test]
    fn formats_ports() {
        assert_eq!(format_port(&json!({"PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"})).unwrap(), "8080→80/tcp");
        assert_eq!(format_port(&json!({"PrivatePort": 5432, "Type": "tcp"})).unwrap(), "5432/tcp");
        assert!(format_port(&json!({})).is_none());
    }

    #[test]
    fn compacts_container() {
        let c = json!({
            "Id": "e4d0b83904f0e07129b6", "Names": ["/web-1"], "Image": "app:latest",
            "State": "running", "Status": "Up 2 hours (healthy)", "Created": 5,
            "Ports": [{"PrivatePort": 80, "PublicPort": 8080, "Type": "tcp", "IP": "0.0.0.0"},
                      {"PrivatePort": 80, "PublicPort": 8080, "Type": "tcp", "IP": "::"}],
            "Labels": {"com.docker.compose.project": "shop", "com.docker.compose.service": "web"}
        });
        let v = compact(&c);
        assert_eq!(v["id"], "e4d0b83904f0");
        assert_eq!(v["name"], "web-1");
        assert_eq!(v["health"], "healthy");
        assert_eq!(v["ports"], json!(["8080→80/tcp"]));
        assert_eq!(v["project"], "shop");
    }

    #[test]
    fn computes_cpu_and_memory() {
        let st = json!({
            "cpu_stats": {"cpu_usage": {"total_usage": 300}, "system_cpu_usage": 2000, "online_cpus": 4},
            "precpu_stats": {"cpu_usage": {"total_usage": 100}, "system_cpu_usage": 1000},
            "memory_stats": {"usage": 1000, "stats": {"inactive_file": 300}}
        });
        assert!((cpu_percent(&st) - 80.0).abs() < 1e-9);
        assert_eq!(mem_used(&st), 700);
        assert_eq!(cpu_percent(&json!({})), 0.0);
    }

    #[test]
    fn event_filter_is_encoded_and_skips_exec_noise() {
        let p = events_path();
        assert!(p.starts_with("/events?filters=%7B%22") && p.contains("health_status") && !p.contains("exec"));
        assert!(!p.contains(['"', '{', ' ']));
    }

    #[test]
    fn rejects_bad_ids() {
        assert!(valid_id("web-1"));
        assert!(valid_id("e4d0b83904f0"));
        assert!(!valid_id("../images"));
        assert!(!valid_id("a?b"));
        assert!(!valid_id(""));
    }
}
