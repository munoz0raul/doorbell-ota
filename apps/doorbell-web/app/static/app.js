/* doorbell-web dashboard client.
   Polls /api/state every 3s and re-renders. No framework, no external assets. */
(function () {
  "use strict";

  var REFRESH_MS = 3000;
  var $ = function (id) { return document.getElementById(id); };
  var esc = function (s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  };
  var initials = function (name) {
    var parts = String(name || "?").trim().split(/[\s._-]+/).filter(Boolean);
    return ((parts[0] || "?")[0] + (parts.length > 1 ? parts[parts.length - 1][0] : "")).toUpperCase();
  };

  function rel(ts, now) {
    if (!ts) return "—";
    var d = Math.max(0, now - ts);
    if (d < 5) return "just now";
    if (d < 60) return Math.floor(d) + "s ago";
    if (d < 3600) return Math.floor(d / 60) + "m ago";
    if (d < 86400) return Math.floor(d / 3600) + "h ago";
    return Math.floor(d / 86400) + "d ago";
  }
  function clock(ts) {
    if (!ts) return "";
    var dt = new Date(ts * 1000);
    return dt.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
  }

  function renderStats(s) {
    $("stat-enrolled").textContent = s.stats.enrolled;
    $("stat-seen").textContent = s.stats.seen_today;
    $("stat-unlocks").textContent = s.stats.unlocks_today;
    $("stat-last").textContent = s.stats.last_event_ts ? rel(s.stats.last_event_ts, s.now) : "none yet";
    if (s.device) $("device").textContent = s.device;
  }

  function renderRoster(s) {
    var el = $("roster");
    $("people-count").textContent = s.people.length ? s.people.length : "";
    if (!s.people.length) {
      el.className = "";
      el.innerHTML =
        '<div class="empty" style="grid-column:1/-1">' +
        '<span class="big">👤</span>Nobody enrolled yet.' +
        '<div class="hint">Show a LinkedIn QR code to the camera to enroll.</div></div>';
      return;
    }
    el.className = "roster";
    el.innerHTML = s.people.map(function (p) {
      var av = p.thumb
        ? '<img class="avatar" src="/thumbs/' + esc(p.thumb) + '" alt="" loading="lazy">'
        : '<div class="avatar">' + esc(initials(p.name)) + "</div>";
      var times = p.enroll_count > 1 ? p.enroll_count + "×" : "";
      return (
        '<div class="person">' + av +
        '<div class="pname" title="' + esc(p.name) + '">' + esc(p.name) + "</div>" +
        '<div class="pmeta">' + esc(rel(p.last_enrolled, s.now)) + (times ? " · " + times : "") + "</div>" +
        '<div class="pbadge">' + esc(p.source || "enrolled") + "</div></div>"
      );
    }).join("");
  }

  function renderLog(s) {
    var el = $("log");
    $("log-count").textContent = s.detections.length ? s.detections.length : "";
    if (!s.detections.length) {
      el.innerHTML =
        '<div class="empty"><span class="big">' + (s.db_present ? "🔔" : "📷") + "</span>" +
        (s.db_present ? "No activity yet." : "Waiting for the doorbell to start.") +
        '<div class="hint">' +
        (s.db_present ? "Faces the door sees will appear here." : "This dashboard reads the app's on-device state.") +
        "</div></div>";
      return;
    }
    el.innerHTML = s.detections.map(function (d) {
      var dec = d.decision || "deny";
      var known = d.name && dec !== "deny" ? true : !!d.name;
      var thumb = d.thumb
        ? '<img class="thumb" src="/thumbs/' + esc(d.thumb) + '" alt="" loading="lazy">'
        : '<div class="thumb">' + (dec === "unlock" ? "✓" : dec === "enroll" ? "✦" : "?") + "</div>";
      var nameHtml = d.name
        ? '<span class="name">' + esc(d.name) + "</span>"
        : '<span class="name unknown">Unknown</span>';
      var score = (d.score != null)
        ? '<span class="score"><span class="bar"><span style="width:' +
          Math.round(Math.max(0, Math.min(1, d.score)) * 100) + '%"></span></span>' +
          Math.round(d.score * 100) + "%</span>"
        : "";
      var chipLabel = dec === "unlock" ? "unlocked" : dec === "enroll" ? "enrolled" : "denied";
      return (
        '<li class="entry ' + esc(dec) + '">' + thumb +
        '<div class="who">' + nameHtml +
        '<div class="sub">' + score + (score ? "" : "") + "</div></div>" +
        '<div class="right"><span class="chip ' + esc(dec) + '">' + chipLabel + "</span>" +
        '<span class="time" title="' + esc(clock(d.ts)) + '">' + esc(rel(d.ts, s.now)) + "</span></div></li>"
      );
    }).join("");
  }

  function setStatus(state, label) {
    var box = $("status");
    box.setAttribute("data-state", state);
    $("status-label").textContent = label;
  }

  var failures = 0;
  function tick() {
    fetch("/api/state", { cache: "no-store" })
      .then(function (r) { if (!r.ok) throw new Error(r.status); return r.json(); })
      .then(function (s) {
        failures = 0;
        setStatus("live", "live");
        renderStats(s);
        renderRoster(s);
        renderLog(s);
      })
      .catch(function () {
        failures++;
        setStatus(failures > 2 ? "down" : "stale", failures > 2 ? "offline" : "reconnecting…");
      });
  }

  tick();
  setInterval(tick, REFRESH_MS);
})();
