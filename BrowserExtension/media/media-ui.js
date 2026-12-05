// MacGet media UI wiring — FIREFOX ONLY. Never packaged for Chrome.
//
// Loaded by both popup-media.html and options-media.html, which build.sh splices
// into the shared pages. It runs BEFORE popup.js / options.js (its <script> sits
// mid-body, theirs at the end), so it registers into the extension points those
// scripts read at startup rather than calling into them.
//
// Guarded per page by an element that only exists there, so one file serves both.

"use strict";

(() => {
  const $ = (id) => document.getElementById(id);

  // ---- popup: the "Send video" action + the Recent-list glyph ---------------

  if ($("sendVideo")) {
    const glyphs = (globalThis.MACGET_KIND_GLYPHS = globalThis.MACGET_KIND_GLYPHS || {});
    const classes = (globalThis.MACGET_KIND_CLASSES = globalThis.MACGET_KIND_CLASSES || {});

    glyphs.media = '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M6 4.2v7.6a.5.5 0 0 0 .76.43l6.1-3.8a.5.5 0 0 0 0-.86l-6.1-3.8A.5.5 0 0 0 6 4.2Z"/></svg>';
    classes.media = " video";

    const api = globalThis.browser || globalThis.chrome;
    let noteTimer = null;

    const showNote = (text, kind) => {
      const note = $("actionNote");
      note.textContent = text;
      note.className = "action-note" + (kind ? " " + kind : "");
      clearTimeout(noteTimer);
      if (kind) noteTimer = setTimeout(() => { note.textContent = ""; note.className = "action-note"; }, 4000);
    };

    const currentTab = async () => {
      const tabs = await api.tabs.query({ active: true, currentWindow: true });
      return tabs && tabs[0];
    };

    // Run one capture action, keeping the button disabled until it resolves.
    // loadRecent / refreshHealth are declared by popup.js, which runs after this
    // file; they are resolved at click time, by which point it has.
    const runAction = async (button, buildMessage, pendingText) => {
      const tab = await currentTab();
      if (!tab || !isCapturable(tab.url)) {
        showNote("This page can't be captured — MacGet handles http and https only.", "bad");
        return;
      }
      button.disabled = true;
      showNote(pendingText);
      try {
        const result = await api.runtime.sendMessage(buildMessage(tab));
        if (result && result.ok) {
          showNote("Sent to MacGet.", "ok");
          loadRecent();
        } else {
          showNote((result && result.error) || "MacGet didn't take it.", "bad");
        }
      } catch (_) {
        showNote("The extension's background worker isn't responding.", "bad");
      } finally {
        button.disabled = false;
        refreshHealth(false);
      }
    };

    $("sendVideo").addEventListener("click", (e) => {
      runAction(
        e.currentTarget,
        (tab) => ({ type: "macget-media", pageUrl: tab.url, title: tab.title }),
        "Sending the video on this page…"
      );
    });
  }

  // ---- options: the "Video button" settings section ------------------------

  if ($("showVideoButton")) {
    const sections = (globalThis.MACGET_OPTION_SECTIONS = globalThis.MACGET_OPTION_SECTIONS || []);

    sections.push({
      defaults: {
        showVideoButton: true,
        videoButtonCorner: "top-right",
        videoButtonHiddenHosts: [],
      },

      load(cfg) {
        $("showVideoButton").checked = cfg.showVideoButton !== false;
        $("videoCorner").value = cfg.videoButtonCorner || "top-right";
        $("videoHidden").value = (cfg.videoButtonHiddenHosts || []).join("\n");
      },

      // parseHostList comes from options.js; this runs on save, well after it loads.
      collect() {
        return {
          showVideoButton: $("showVideoButton").checked,
          videoButtonCorner: $("videoCorner").value,
          videoButtonHiddenHosts: parseHostList($("videoHidden").value),
        };
      },

      fields: ["showVideoButton", "videoCorner", "videoHidden"],
    });
  }
})();
