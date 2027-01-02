/* AfterTalk Exhaustive Test Matrix — Zero-Dependency Static Dashboard */
(function () {
  "use strict";

  const STATUS_LABELS = {
    pass: "PASS",
    fail: "FAIL",
    skip: "SKIP",
    untested: "UNTESTED",
    na: "N/A",
    planned: "PLANNED",
  };

  const state = {
    catalog: null,
    results: null,
    history: null,
    selectedRunId: null,
    search: "",
    area: "all",
    targetFilter: "all",
    statusFilter: "all",
    quickFilter: "all",
    collapsedAreas: new Set(),
    activeDrawer: null,
  };

  const els = {};

  function cacheElements() {
    els.title = document.getElementById("matrix-title");
    els.subtitle = document.getElementById("matrix-subtitle");
    els.metaSha = document.getElementById("meta-sha");
    els.metaTimestamp = document.getElementById("meta-timestamp");
    els.historySelect = document.getElementById("history-select");
    els.loadError = document.getElementById("load-error");

    els.overallPct = document.getElementById("overall-pct");
    els.overallBarPass = document.getElementById("overall-bar-pass");
    els.overallBarFail = document.getElementById("overall-bar-fail");
    els.overallBarSkip = document.getElementById("overall-bar-skip");
    els.countPass = document.getElementById("count-pass");
    els.countFail = document.getElementById("count-fail");
    els.countSkip = document.getElementById("count-skip");
    els.countUntested = document.getElementById("count-untested");
    els.countPlanned = document.getElementById("count-planned");
    els.countTests = document.getElementById("count-tests");
    els.osProgressGrid = document.getElementById("os-progress-grid");

    els.searchInput = document.getElementById("search-input");
    els.areaFilter = document.getElementById("area-filter");
    els.targetFilter = document.getElementById("target-filter");
    els.statusFilter = document.getElementById("status-filter");
    els.visibleCounter = document.getElementById("visible-counter");
    els.btnExpandAll = document.getElementById("btn-expand-all");
    els.btnCollapseAll = document.getElementById("btn-collapse-all");
    els.btnResetFilters = document.getElementById("btn-reset-filters");

    els.thead = document.getElementById("matrix-thead");
    els.tbody = document.getElementById("matrix-tbody");
    els.emptyState = document.getElementById("empty-state");
    els.footerRunLabel = document.getElementById("footer-run-label");

    els.drawerBackdrop = document.getElementById("drawer-backdrop");
    els.drawer = document.getElementById("detail-drawer");
    els.drawerClose = document.getElementById("drawer-close");
    els.drawerTestId = document.getElementById("drawer-test-id");
    els.drawerTargetLabel = document.getElementById("drawer-target-label");
    els.drawerStatusBadge = document.getElementById("drawer-status-badge");
    els.drawerTitle = document.getElementById("drawer-title");
    els.drawerArea = document.getElementById("drawer-area");
    els.drawerDuration = document.getElementById("drawer-duration");
    els.drawerTopology = document.getElementById("drawer-topology");
    els.drawerUpdated = document.getElementById("drawer-updated");
    els.drawerDescription = document.getElementById("drawer-description");
    els.drawerVerification = document.getElementById("drawer-verification");
    els.drawerRefs = document.getElementById("drawer-refs");
    els.drawerCommand = document.getElementById("drawer-command");
    els.btnCopyCmd = document.getElementById("btn-copy-cmd");
    els.drawerNotesSection = document.getElementById("drawer-notes-section");
    els.drawerNotes = document.getElementById("drawer-notes");
    els.drawerStdout = document.getElementById("drawer-stdout");
    els.drawerStderr = document.getElementById("drawer-stderr");
    els.drawerPacket = document.getElementById("drawer-packet");
    els.shotGuestFrame = document.getElementById("shot-guest-frame");
    els.shotGuiFrame = document.getElementById("shot-gui-frame");

    els.lightbox = document.getElementById("lightbox");
    els.lightboxClose = document.getElementById("lightbox-close");
    els.lightboxImg = document.getElementById("lightbox-img");
    els.lightboxCaption = document.getElementById("lightbox-caption");
  }

  async function fetchJson(path) {
    const resp = await fetch(path, { cache: "no-store" });
    if (!resp.ok) {
      throw new Error(`HTTP ${resp.status} loading ${path}`);
    }
    return resp.json();
  }

  function showLoadError(err) {
    els.loadError.classList.remove("hidden");
    const isFile = window.location.protocol === "file:";
    const hint = isFile
      ? " Browsers block fetch() on file:// URLs — run `python3 -m http.server -d docs/test-matrix 8080` and open http://localhost:8080/."
      : "";
    els.loadError.textContent = `Unable to load test matrix data (${err.message}).${hint}`;
  }

  function formatTimestamp(iso) {
    if (!iso) return "—";
    try {
      const d = new Date(iso);
      if (Number.isNaN(d.getTime())) return iso;
      return d.toISOString().replace("T", " ").replace(/\.\d+Z$/, " UTC");
    } catch (_) {
      return iso;
    }
  }

  function formatDuration(ms) {
    if (ms === null || ms === undefined || Number.isNaN(Number(ms))) return "";
    const n = Number(ms);
    if (n < 1000) return `${Math.round(n)}ms`;
    if (n < 60000) return `${(n / 1000).toFixed(1)}s`;
    const mins = Math.floor(n / 60000);
    const secs = ((n % 60000) / 1000).toFixed(0).padStart(2, "0");
    return `${mins}m${secs}s`;
  }

  function getCell(test, targetId) {
    const testMap = state.results && state.results.results && state.results.results[test.id];
    if (testMap && testMap[targetId]) {
      return testMap[targetId];
    }
    const applicable = Array.isArray(test.targets) && test.targets.includes(targetId);
    if (!applicable) {
      return { status: "na" };
    }
    return {
      status: test.defaultStatus || "untested",
      command: test.command || "",
      stdout: "",
      stderr: "",
      packetSnippet: "",
      screenshots: { guest: null, gui: null },
    };
  }

  function visibleTargets() {
    const all = state.catalog.targets;
    const tf = state.targetFilter;
    if (tf === "all") return all;
    if (tf === "phase1-m68k") {
      return all.filter((t) => t.group === "classic-m68k");
    }
    if (tf === "phase1-all") {
      return all.filter((t) => t.phase === 1);
    }
    if (tf === "phase2-ppc") {
      return all.filter((t) => t.group === "classic-ppc");
    }
    if (tf === "phase3-new") {
      return all.filter((t) => t.phase === 3);
    }
    if (tf === "ltoudp") {
      return all.filter((t) => t.group === "classic-68k-lt" || t.group === "apple-iigs");
    }
    return all.filter((t) => t.id === tf);
  }

  function computeStats() {
    const counts = { pass: 0, fail: 0, skip: 0, untested: 0, na: 0, planned: 0 };
    const byTarget = {};
    for (const t of state.catalog.targets) {
      byTarget[t.id] = { pass: 0, fail: 0, skip: 0, untested: 0, na: 0, planned: 0, applicable: 0 };
    }

    for (const test of state.catalog.tests) {
      for (const target of state.catalog.targets) {
        const cell = getCell(test, target.id);
        const st = STATUS_LABELS[cell.status] ? cell.status : "untested";
        counts[st] += 1;
        byTarget[target.id][st] += 1;
        if (st !== "na" && st !== "planned") {
          byTarget[target.id].applicable += 1;
        }
      }
    }

    const applicable = counts.pass + counts.fail + counts.skip + counts.untested;
    const passRate = applicable > 0 ? (counts.pass / applicable) * 100 : 0;
    return { counts, applicable, passRate, byTarget };
  }

  function renderMeta() {
    const r = state.results || {};
    els.metaSha.textContent = r.gitSha || "—";
    els.metaTimestamp.textContent = formatTimestamp(r.timestamp);
    const label = r.label || r.runId || "Current run";
    els.footerRunLabel.textContent = `${label}${r.gitBranch ? ` (${r.gitBranch})` : ""}`;
  }

  function renderSummary() {
    const stats = computeStats();
    els.overallPct.textContent = `${stats.passRate.toFixed(1)}%`;
    els.countPass.textContent = String(stats.counts.pass);
    els.countFail.textContent = String(stats.counts.fail);
    els.countSkip.textContent = String(stats.counts.skip);
    els.countUntested.textContent = String(stats.counts.untested);
    els.countPlanned.textContent = String(stats.counts.planned);
    els.countTests.textContent = String(state.catalog.tests.length);

    const denom = Math.max(1, stats.applicable);
    els.overallBarPass.style.width = `${(stats.counts.pass / denom) * 100}%`;
    els.overallBarFail.style.width = `${(stats.counts.fail / denom) * 100}%`;
    els.overallBarSkip.style.width = `${(stats.counts.skip / denom) * 100}%`;

    els.osProgressGrid.textContent = "";
    for (const target of state.catalog.targets) {
      const ts = stats.byTarget[target.id];
      const td = Math.max(1, ts.applicable);
      const pct = ts.applicable > 0 ? (ts.pass / ts.applicable) * 100 : 0;

      const card = document.createElement("div");
      card.className = "os-card" + (state.targetFilter === target.id ? " selected" : "");
      card.title = `${target.label}: ${target.description}`;
      card.addEventListener("click", () => {
        if (state.targetFilter === target.id) {
          state.targetFilter = "all";
        } else {
          state.targetFilter = target.id;
        }
        state.quickFilter = "all";
        syncControlInputs();
        renderSummary();
        renderMatrix();
      });

      const top = document.createElement("div");
      top.className = "os-card-top";

      const name = document.createElement("span");
      name.className = "os-name";
      name.textContent = target.label;

      const tag = document.createElement("span");
      tag.className = "phase-tag";
      if (target.group === "classic-68k-lt") {
        tag.classList.add("p3-ltoudp");
        tag.textContent = "P3 LToUDP";
      } else if (target.group === "classic-m68k") {
        tag.classList.add("p1-m68k");
        tag.textContent = "P1 m68k";
      } else if (target.group === "classic-ppc") {
        tag.classList.add("p2-ppc");
        tag.textContent = "P2 PPC";
      } else if (target.group === "macosx-ppc") {
        tag.classList.add("p3-macosx");
        tag.textContent = "P3 OS X";
      } else if (target.group === "apple-iigs") {
        tag.classList.add("p3-a2gs");
        tag.textContent = "IIgs";
      } else if (target.group === "wasm") {
        tag.textContent = "WASI";
      } else {
        tag.textContent = "Host";
      }

      top.append(name, tag);

      const track = document.createElement("div");
      track.className = "progress-track";
      const segPass = document.createElement("div");
      segPass.className = "progress-seg seg-pass";
      segPass.style.width = `${(ts.pass / td) * 100}%`;
      const segFail = document.createElement("div");
      segFail.className = "progress-seg seg-fail";
      segFail.style.width = `${(ts.fail / td) * 100}%`;
      const segSkip = document.createElement("div");
      segSkip.className = "progress-seg seg-skip";
      segSkip.style.width = `${(ts.skip / td) * 100}%`;
      track.append(segPass, segFail, segSkip);

      const bottom = document.createElement("div");
      bottom.className = "os-stats";
      const left = document.createElement("span");
      left.textContent = `${ts.pass}/${ts.applicable} pass` + (ts.fail > 0 ? ` · ${ts.fail} fail` : "");
      const right = document.createElement("span");
      right.textContent = `${pct.toFixed(0)}%`;
      bottom.append(left, right);

      card.append(top, track, bottom);
      els.osProgressGrid.appendChild(card);
    }
  }

  function populateDropdowns() {
    els.areaFilter.textContent = "";
    const allOpt = document.createElement("option");
    allOpt.value = "all";
    allOpt.textContent = `All ${state.catalog.areas.length} Subsystems`;
    els.areaFilter.appendChild(allOpt);
    for (const area of state.catalog.areas) {
      const opt = document.createElement("option");
      opt.value = area.id;
      opt.textContent = `${area.number}. ${area.name}`;
      els.areaFilter.appendChild(opt);
    }

    // Add individual target options below group presets
    for (const target of state.catalog.targets) {
      const opt = document.createElement("option");
      opt.value = target.id;
      opt.textContent = `${target.label} (${target.arch})`;
      els.targetFilter.appendChild(opt);
    }
  }

  function populateHistorySelect() {
    els.historySelect.textContent = "";
    const runs = (state.history && Array.isArray(state.history.runs) && state.history.runs.length > 0)
      ? state.history.runs
      : [{
          runId: (state.results && state.results.runId) || "latest",
          label: (state.results && state.results.label) || "Latest results.json",
          timestamp: state.results && state.results.timestamp,
          resultsFile: "results.json",
        }];

    for (const run of runs) {
      const opt = document.createElement("option");
      opt.value = run.runId;
      const pct = run.summary && typeof run.summary.passRate === "number"
        ? ` (${run.summary.passRate.toFixed(0)}%)`
        : "";
      opt.textContent = `${run.label || run.runId}${pct}`;
      els.historySelect.appendChild(opt);
    }
    if (state.selectedRunId) {
      els.historySelect.value = state.selectedRunId;
    }
  }

  function matchesSearch(test, query) {
    if (!query) return true;
    const q = query.toLowerCase();
    const haystack = [
      test.id,
      test.title,
      test.description,
      test.verification,
      test.command,
      ...(test.refs || []),
      ...(test.swiftTestFilters || []),
    ]
      .filter(Boolean)
      .join(" ")
      .toLowerCase();
    return haystack.includes(q);
  }

  function testMatchesFilters(test, targets) {
    if (state.area !== "all" && test.area !== state.area) return false;
    if (!matchesSearch(test, state.search)) return false;

    const statuses = targets.map((t) => getCell(test, t.id).status);

    // When filtering to a subset of targets (like Phase 1 m68k), hide rows that are N/A for all visible columns
    if (state.targetFilter !== "all" && statuses.every((s) => s === "na")) {
      return false;
    }

    if (state.statusFilter !== "all") {
      if (!statuses.includes(state.statusFilter)) return false;
    }
    return true;
  }

  function renderMatrix() {
    const targets = visibleTargets();

    // Header
    els.thead.textContent = "";
    const headRow = document.createElement("tr");

    const thId = document.createElement("th");
    thId.className = "col-id";
    thId.textContent = "ID";

    const thTitle = document.createElement("th");
    thTitle.className = "col-title";
    thTitle.textContent = "Test Case";

    headRow.append(thId, thTitle);

    for (const target of targets) {
      const th = document.createElement("th");
      th.className = "col-target";
      th.title = `${target.label} — ${target.description}`;
      const labelNode = document.createTextNode(target.shortLabel || target.label);
      const sub = document.createElement("span");
      sub.className = "th-target-sub";
      sub.textContent = target.arch;
      th.append(labelNode, sub);
      headRow.appendChild(th);
    }
    els.thead.appendChild(headRow);

    // Body grouped by area
    els.tbody.textContent = "";
    const testsByArea = new Map();
    for (const area of state.catalog.areas) {
      testsByArea.set(area.id, []);
    }
    let visibleCount = 0;

    for (const test of state.catalog.tests) {
      if (!testMatchesFilters(test, targets)) continue;
      visibleCount += 1;
      if (!testsByArea.has(test.area)) {
        testsByArea.set(test.area, []);
      }
      testsByArea.get(test.area).push(test);
    }

    els.visibleCounter.textContent = `Showing ${visibleCount} of ${state.catalog.tests.length} tests`;
    els.emptyState.classList.toggle("hidden", visibleCount > 0);

    for (const area of state.catalog.areas) {
      const areaTests = testsByArea.get(area.id) || [];
      if (areaTests.length === 0) continue;

      const isCollapsed = state.collapsedAreas.has(area.id);

      let aPass = 0;
      let aFail = 0;
      let aUntested = 0;
      for (const test of areaTests) {
        for (const t of targets) {
          const st = getCell(test, t.id).status;
          if (st === "pass") aPass += 1;
          else if (st === "fail") aFail += 1;
          else if (st === "untested") aUntested += 1;
        }
      }

      const areaRow = document.createElement("tr");
      areaRow.className = "area-row";
      const areaTd = document.createElement("td");
      areaTd.colSpan = 2 + targets.length;
      areaTd.addEventListener("click", () => {
        if (state.collapsedAreas.has(area.id)) {
          state.collapsedAreas.delete(area.id);
        } else {
          state.collapsedAreas.add(area.id);
        }
        renderMatrix();
      });

      const flex = document.createElement("div");
      flex.className = "area-header-flex";

      const titleWrap = document.createElement("div");
      titleWrap.className = "area-title-wrap";
      const chev = document.createElement("span");
      chev.className = "area-chevron";
      chev.textContent = isCollapsed ? "▸" : "▾";
      const num = document.createElement("span");
      num.className = "area-num";
      num.textContent = String(area.number);
      const titleText = document.createElement("span");
      titleText.textContent = area.name;
      titleWrap.append(chev, num, titleText);

      const badges = document.createElement("div");
      badges.className = "area-badges";
      const countLabel = document.createElement("span");
      countLabel.textContent = `${areaTests.length} tests`;
      badges.appendChild(countLabel);

      if (aPass > 0) {
        const p = document.createElement("span");
        p.className = "area-count-pill area-count-pass";
        p.textContent = `${aPass} pass`;
        badges.appendChild(p);
      }
      if (aFail > 0) {
        const f = document.createElement("span");
        f.className = "area-count-pill area-count-fail";
        f.textContent = `${aFail} fail`;
        badges.appendChild(f);
      }
      if (aUntested > 0) {
        const u = document.createElement("span");
        u.className = "area-count-pill area-count-untested";
        u.textContent = `${aUntested} untested`;
        badges.appendChild(u);
      }

      flex.append(titleWrap, badges);
      areaTd.appendChild(flex);
      areaRow.appendChild(areaTd);
      els.tbody.appendChild(areaRow);

      if (isCollapsed) continue;

      for (const test of areaTests) {
        const tr = document.createElement("tr");
        tr.className = "test-row";

        const tdId = document.createElement("td");
        tdId.className = "cell-id";
        tdId.textContent = test.id;

        const tdTitle = document.createElement("td");
        const titleDiv = document.createElement("div");
        titleDiv.className = "test-title-main";
        titleDiv.textContent = test.title;
        tdTitle.appendChild(titleDiv);

        if ((test.refs && test.refs.length > 0) || test.topology === "multi-zone") {
          const metaDiv = document.createElement("div");
          metaDiv.className = "test-title-meta";
          if (test.topology === "multi-zone") {
            const topo = document.createElement("span");
            topo.className = "test-ref-inline";
            topo.textContent = "multi-zone";
            metaDiv.appendChild(topo);
          }
          for (const ref of (test.refs || []).slice(0, 3)) {
            const sp = document.createElement("span");
            sp.className = "test-ref-inline";
            sp.textContent = ref;
            metaDiv.appendChild(sp);
          }
          tdTitle.appendChild(metaDiv);
        }

        tr.append(tdId, tdTitle);

        for (const target of targets) {
          const cell = getCell(test, target.id);
          const status = STATUS_LABELS[cell.status] ? cell.status : "untested";

          const td = document.createElement("td");
          td.className = "cell-status";

          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = `cell-btn status-${status}`;
          btn.setAttribute("aria-label", `${test.id} on ${target.label}: ${STATUS_LABELS[status]}`);
          btn.addEventListener("click", () => openDrawer(test, target, cell));

          const stSpan = document.createElement("span");
          stSpan.textContent = STATUS_LABELS[status];
          btn.appendChild(stSpan);

          const dur = formatDuration(cell.durationMs);
          if (dur) {
            const durSpan = document.createElement("span");
            durSpan.className = "cell-duration";
            durSpan.textContent = dur;
            btn.appendChild(durSpan);
          }

          td.appendChild(btn);
          tr.appendChild(td);
        }

        els.tbody.appendChild(tr);
      }
    }
  }

  function renderScreenshotFrame(container, src, caption) {
    container.textContent = "";
    if (!src) {
      const ph = document.createElement("div");
      ph.className = "shot-placeholder";
      ph.textContent = "No screenshot captured yet";
      container.appendChild(ph);
      return;
    }
    const img = document.createElement("img");
    img.src = src;
    img.alt = caption;
    img.loading = "lazy";
    img.addEventListener("click", () => openLightbox(src, caption));
    container.appendChild(img);
  }

  function setLogBlock(el, content, emptyText) {
    el.classList.toggle("log-empty", !content);
    el.textContent = content || emptyText;
  }

  function openDrawer(test, target, cell) {
    state.activeDrawer = { test, target, cell };
    const areaObj = state.catalog.areas.find((a) => a.id === test.area);
    const status = STATUS_LABELS[cell.status] ? cell.status : "untested";

    els.drawerTestId.textContent = test.id;
    els.drawerTargetLabel.textContent = `${target.label} (${target.arch})`;
    els.drawerStatusBadge.className = `badge status-${status}`;
    els.drawerStatusBadge.textContent = STATUS_LABELS[status];
    els.drawerTitle.textContent = test.title;
    els.drawerArea.textContent = areaObj ? `${areaObj.number}. ${areaObj.name}` : test.area;
    els.drawerDuration.textContent = formatDuration(cell.durationMs) || "—";
    els.drawerTopology.textContent = `${test.topology || "shared"} / ${test.automation || "hybrid"}`;
    els.drawerUpdated.textContent = formatTimestamp(cell.updatedAt || (state.results && state.results.timestamp));
    els.drawerDescription.textContent = test.description || "";
    els.drawerVerification.textContent = test.verification || "";

    els.drawerRefs.textContent = "";
    for (const ref of test.refs || []) {
      const tag = document.createElement("span");
      tag.className = "ref-tag";
      tag.textContent = ref;
      els.drawerRefs.appendChild(tag);
    }

    els.drawerCommand.textContent = cell.command || test.command || "(no command specified)";

    const notes = cell.notes || (status === "na" ? `Not applicable on ${target.label}.` : "");
    els.drawerNotesSection.classList.toggle("hidden", !notes);
    els.drawerNotes.textContent = notes;

    setLogBlock(els.drawerStdout, cell.stdout, "(no stdout captured)");
    setLogBlock(els.drawerStderr, cell.stderr, "(no stderr captured)");
    setLogBlock(els.drawerPacket, cell.packetSnippet, "(no packet capture snippet attached)");

    const shots = cell.screenshots || {};
    renderScreenshotFrame(els.shotGuestFrame, shots.guest, `${test.id} — ${target.label} QEMU guest`);
    renderScreenshotFrame(els.shotGuiFrame, shots.gui, `${test.id} — AfterTalk GUI`);

    els.drawerBackdrop.classList.remove("hidden");
    els.drawer.classList.remove("hidden");
    els.drawerClose.focus();
  }

  function closeDrawer() {
    state.activeDrawer = null;
    els.drawerBackdrop.classList.add("hidden");
    els.drawer.classList.add("hidden");
  }

  function openLightbox(src, caption) {
    els.lightboxImg.src = src;
    els.lightboxImg.alt = caption;
    els.lightboxCaption.textContent = caption;
    els.lightbox.classList.remove("hidden");
  }

  function closeLightbox() {
    els.lightbox.classList.add("hidden");
    els.lightboxImg.removeAttribute("src");
  }

  function syncControlInputs() {
    els.searchInput.value = state.search;
    els.areaFilter.value = state.area;
    els.targetFilter.value = state.targetFilter;
    els.statusFilter.value = state.statusFilter;

    document.querySelectorAll(".pill-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.quick === state.quickFilter);
    });
  }

  function bindEvents() {
    els.searchInput.addEventListener("input", (e) => {
      state.search = e.target.value.trim();
      renderMatrix();
    });

    els.areaFilter.addEventListener("change", (e) => {
      state.area = e.target.value;
      renderMatrix();
    });

    els.targetFilter.addEventListener("change", (e) => {
      state.targetFilter = e.target.value;
      if (e.target.value === "phase1-m68k") state.quickFilter = "phase1-m68k";
      else if (e.target.value === "phase3-new") state.quickFilter = "phase3-new";
      else state.quickFilter = "all";
      syncControlInputs();
      renderSummary();
      renderMatrix();
    });

    els.statusFilter.addEventListener("change", (e) => {
      state.statusFilter = e.target.value;
      if (e.target.value === "fail") state.quickFilter = "failures";
      else if (e.target.value === "untested") state.quickFilter = "untested";
      else if (e.target.value === "planned") state.quickFilter = "planned";
      else state.quickFilter = "all";
      syncControlInputs();
      renderMatrix();
    });

    document.querySelectorAll(".pill-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        const mode = btn.dataset.quick;
        state.quickFilter = mode;
        if (mode === "all") {
          state.targetFilter = "all";
          state.statusFilter = "all";
        } else if (mode === "phase1-m68k") {
          state.targetFilter = "phase1-m68k";
          state.statusFilter = "all";
        } else if (mode === "phase3-new") {
          state.targetFilter = "phase3-new";
          state.statusFilter = "all";
        } else if (mode === "failures") {
          state.statusFilter = "fail";
        } else if (mode === "untested") {
          state.statusFilter = "untested";
        } else if (mode === "planned") {
          state.statusFilter = "planned";
        }
        syncControlInputs();
        renderSummary();
        renderMatrix();
      });
    });

    els.btnExpandAll.addEventListener("click", () => {
      state.collapsedAreas.clear();
      renderMatrix();
    });

    els.btnCollapseAll.addEventListener("click", () => {
      for (const area of state.catalog.areas) {
        state.collapsedAreas.add(area.id);
      }
      renderMatrix();
    });

    els.btnResetFilters.addEventListener("click", () => {
      state.search = "";
      state.area = "all";
      state.targetFilter = "all";
      state.statusFilter = "all";
      state.quickFilter = "all";
      state.collapsedAreas.clear();
      syncControlInputs();
      renderSummary();
      renderMatrix();
    });

    els.historySelect.addEventListener("change", async (e) => {
      const runId = e.target.value;
      const runs = (state.history && state.history.runs) || [];
      const selected = runs.find((r) => r.runId === runId);
      if (!selected || !selected.resultsFile) return;
      try {
        els.loadError.classList.add("hidden");
        state.results = await fetchJson(selected.resultsFile);
        state.selectedRunId = runId;
        renderMeta();
        renderSummary();
        renderMatrix();
      } catch (err) {
        showLoadError(err);
      }
    });

    els.drawerClose.addEventListener("click", closeDrawer);
    els.drawerBackdrop.addEventListener("click", closeDrawer);
    els.lightboxClose.addEventListener("click", closeLightbox);
    els.lightbox.addEventListener("click", (e) => {
      if (e.target === els.lightbox) closeLightbox();
    });

    els.btnCopyCmd.addEventListener("click", async () => {
      const txt = els.drawerCommand.textContent || "";
      try {
        await navigator.clipboard.writeText(txt);
        els.btnCopyCmd.textContent = "Copied";
        setTimeout(() => {
          els.btnCopyCmd.textContent = "Copy";
        }, 1200);
      } catch (_) {
        els.btnCopyCmd.textContent = "Copy failed";
      }
    });

    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape") {
        if (!els.lightbox.classList.contains("hidden")) {
          closeLightbox();
        } else if (!els.drawer.classList.contains("hidden")) {
          closeDrawer();
        }
      }
    });
  }

  async function init() {
    cacheElements();
    bindEvents();
    try {
      const [catalog, results, history] = await Promise.all([
        fetchJson("catalog.json"),
        fetchJson("results.json"),
        fetchJson("history.json").catch(() => ({ schemaVersion: 1, runs: [] })),
      ]);
      state.catalog = catalog;
      state.results = results;
      state.history = history;
      state.selectedRunId = results.runId || null;

      if (catalog.title) els.title.textContent = catalog.title;
      populateDropdowns();
      populateHistorySelect();
      renderMeta();
      renderSummary();
      renderMatrix();
    } catch (err) {
      showLoadError(err);
    }
  }

  document.addEventListener("DOMContentLoaded", init);
})();
