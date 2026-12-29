// Markdown editor — third tab option alongside HTML and rich text.
// Backed by EasyMDE, which gives authors a CodeMirror-powered editing
// pane with a toolbar of buttons for common Markdown elements (bold,
// italic, headings, lists, links, etc.) plus a Preview / Side-by-side
// preview mode. We extend the toolbar with custom buttons for IJ's
// custom tags (lj-cut, lj-user, lj-poll, lj-embed) — those tags are
// valid HTML inside Markdown, so they round-trip through the
// Markdown→HTML render at submit time.
//
// MD↔HTML conversion is live and bidirectional:
//
//   * Clicking the Markdown tab converts the textarea contents
//     (HTML — produced by the HTML editor or the RTE-on-leave path)
//     into Markdown via Turndown and instantiates EasyMDE on the
//     textarea so the user sees the visual editor.
//   * Clicking the HTML or RTE tab while in Markdown mode tears down
//     EasyMDE first (which copies the current Markdown source back
//     into the underlying textarea), converts it to HTML via marked,
//     and hands off to the existing usePlainText / useRichText flow.
//   * On form submit, if Markdown is the active mode, EasyMDE is
//     flushed and the textarea Markdown is converted to HTML before
//     the form is sent. The server only ever receives HTML; nothing
//     Markdown-specific is stored.
//
// Round-trips are necessarily lossy (HTML→MD discards anything that
// has no Markdown equivalent — most attributes, custom elements,
// etc.) but symmetric: authors can pop in and out of Markdown to
// make quick edits without the system fighting them.

(function () {
    var turndown = null;
    var easyMDE  = null;

    function getTurndown() {
        if (turndown) return turndown;
        if (typeof TurndownService === 'undefined') return null;
        turndown = new TurndownService({
            headingStyle:     'atx',
            bulletListMarker: '-',
            codeBlockStyle:   'fenced',
            emDelimiter:      '*',
            linkStyle:        'inlined'
        });
        // Preserve IJ custom tags as raw HTML rather than trying to
        // convert them to Markdown (which has no equivalent).
        turndown.keep(['lj-cut', 'lj-user', 'lj-poll', 'lj-embed', 'lj-raw', 'lj-template']);
        // Legacy <lj user="x"> is bare-tag HTML; turndown by default
        // would drop it. Add a passthrough rule.
        turndown.addRule('ljUserLegacy', {
            filter: function (node) { return node.nodeName === 'LJ'; },
            replacement: function (content, node) {
                var u = node.getAttribute('user');
                return u ? '<lj user="' + u + '">' : '';
            }
        });
        return turndown;
    }

    function setEditorMode(mode) {
        var hidden = document.getElementById('editor_mode');
        if (hidden) hidden.value = mode;
    }
    function getEditorMode() {
        var hidden = document.getElementById('editor_mode');
        return hidden ? hidden.value : 'html';
    }

    function setTabClass(id, on) {
        var el = document.getElementById(id);
        if (el) el.className = on ? 'on' : '';
    }

    // Toolbar config for EasyMDE. Built-in items are strings from
    // EasyMDE's default vocabulary; the IJ custom items are objects
    // with their own click handlers.
    function toolbarConfig() {
        return [
            'bold', 'italic', 'strikethrough', 'heading', '|',
            'quote', 'unordered-list', 'ordered-list', '|',
            'link', 'image', 'code', 'horizontal-rule', '|',
            {
                name: 'ljcut',
                action: function (ed) {
                    var cm = ed.codemirror;
                    var sel = cm.getSelection() || 'content behind cut';
                    var label = window.prompt('Cut-link text (optional):') || '';
                    var safe = label.replace(/"/g, '&quot;');
                    cm.replaceSelection(
                        label
                          ? '<lj-cut text="' + safe + '">' + sel + '</lj-cut>'
                          : '<lj-cut>' + sel + '</lj-cut>'
                    );
                    cm.focus();
                },
                className: 'fa fa-cut',
                title: 'Insert lj-cut'
            },
            {
                name: 'ljuser',
                action: function (ed) {
                    var u = window.prompt('Username:');
                    if (!u || !/^\w+$/.test(u)) return;
                    ed.codemirror.replaceSelection('<lj user="' + u + '">');
                    ed.codemirror.focus();
                },
                className: 'fa fa-user',
                title: 'Link to user'
            },
            {
                name: 'ljembed',
                action: function (ed) {
                    var raw = window.prompt('Paste embed code (YouTube iframe, etc.):');
                    if (!raw) return;
                    ed.codemirror.replaceSelection('<lj-embed>\n' + raw + '\n</lj-embed>');
                    ed.codemirror.focus();
                },
                className: 'fa fa-youtube-play',
                title: 'Insert embedded media'
            },
            {
                name: 'ljpoll',
                action: function () {
                    var url = (window.Site && window.Site.siteroot ? window.Site.siteroot : '')
                            + '/tools/fck_poll.bml';
                    window.open(url, 'ljpoll', 'width=640,height=600,scrollbars=yes,resizable=yes');
                },
                className: 'fa fa-bar-chart',
                title: 'Insert poll (opens in new window)'
            },
            '|', 'preview', 'side-by-side', 'fullscreen', '|', 'guide'
        ];
    }

    function attachEasyMDE(textAreaId) {
        if (easyMDE) return;
        if (typeof EasyMDE === 'undefined') return;
        var ta = document.getElementById(textAreaId);
        if (!ta) return;
        // Re-depollute Object.prototype right before EasyMDE init.
        // Browser extensions (DDG Privacy Essentials etc.) sometimes
        // inject toJSON after page load, after rte.js's IIFE-time
        // depollute has already run. EasyMDE's render iterates
        // options.shortcuts via `for (key in obj)` and calls
        // fixShortcut(value) on every key — if any inherited value
        // is a Function, it crashes on .replace().
        if (window.__lj_depollute) window.__lj_depollute();
        easyMDE = new EasyMDE({
            element: ta,
            // Font Awesome 4 is bundled locally (stc/font-awesome/),
            // pulled in via need_res alongside this script. Disable
            // EasyMDE's CDN download so the entry form has no
            // third-party network dependencies.
            autoDownloadFontAwesome: false,
            spellChecker:    false,        // browser native handles this
            status:          ['lines', 'words'],
            sideBySideFullscreen: false,   // less jarring on smaller screens
            toolbar:         toolbarConfig()
            // No `autosave` option — the surrounding update.bml form's
            // own LJDraft autosave handles recovery via the underlying
            // <textarea>, which EasyMDE syncs back via toTextArea().
        });
    }

    function detachEasyMDE() {
        if (!easyMDE) return;
        // toTextArea() copies the current CodeMirror value back into
        // the original <textarea> and unmounts the editor UI.
        easyMDE.toTextArea();
        easyMDE = null;
    }

    // Convert the textarea's current Markdown contents to HTML in
    // place. Used on submit and when leaving Markdown mode. Silent
    // no-op if marked.js isn't loaded or parse throws.
    function markdownToHtml(textAreaId) {
        if (typeof marked === 'undefined') return;
        var ta = document.getElementById(textAreaId);
        if (!ta || !ta.value) return;
        try {
            ta.value = marked.parse(ta.value, { breaks: true, gfm: true });
        } catch (e) { /* leave raw */ }
    }

    // Convert the textarea's current HTML contents to Markdown in
    // place. Used when entering Markdown mode.
    function htmlToMarkdown(textAreaId) {
        var td = getTurndown();
        if (!td) return;
        var ta = document.getElementById(textAreaId);
        if (!ta || !ta.value) return;
        try {
            ta.value = td.turndown(ta.value);
        } catch (e) { /* leave raw */ }
    }

    // Public: switch into Markdown mode. If currently in RTE, drop
    // back to plain HTML first (so the textarea owns the content),
    // convert HTML→MD, then mount EasyMDE on the textarea.
    window.useMarkdown = function (textAreaId /*, statPrefix */) {
        if (getEditorMode() === 'markdown') return false;

        var switched = document.getElementById('switched_rte_on');
        if (switched && switched.value === '1' && typeof window.usePlainText === 'function') {
            window.usePlainText(textAreaId);
        }

        htmlToMarkdown(textAreaId);
        setEditorMode('markdown');
        setTabClass('jplain', false);
        setTabClass('jrich',  false);
        setTabClass('jmd',    true);

        // The HTML-mode insert-image / insert-embed toolbar above the
        // textarea is redundant once EasyMDE has its own toolbar.
        var html_tools = document.getElementById('htmltools');
        if (html_tools) html_tools.style.display = 'none';

        attachEasyMDE(textAreaId);
        return false;
    };

    // Wrap the existing usePlainText / useRichText so that, when
    // they're called while we're in Markdown mode, we tear down
    // EasyMDE (which flushes its current value into the textarea),
    // convert the textarea's MD back to HTML, and then run the
    // original handler.
    var origPlain = window.usePlainText;
    window.usePlainText = function (textAreaId) {
        if (getEditorMode() === 'markdown') {
            detachEasyMDE();
            markdownToHtml(textAreaId);
            setEditorMode('html');
            setTabClass('jmd', false);
        } else {
            setEditorMode('html');
            setTabClass('jmd', false);
        }
        return origPlain ? origPlain.apply(this, arguments) : false;
    };

    var origRich = window.useRichText;
    window.useRichText = function (textAreaId, statPrefix) {
        if (getEditorMode() === 'markdown') {
            detachEasyMDE();
            markdownToHtml(textAreaId);
            setEditorMode('rich');
            setTabClass('jmd', false);
        } else {
            setEditorMode('rich');
            setTabClass('jmd', false);
        }
        return origRich ? origRich.apply(this, arguments) : false;
    };

    // Called as part of the form onsubmit chain. If we're currently
    // in Markdown mode, flush EasyMDE so its current value is in the
    // textarea, then render the textarea's MD to HTML in place. The
    // server receives HTML.
    window.convert_markdown_post = function (textAreaId) {
        if (getEditorMode() !== 'markdown') return;
        if (easyMDE) {
            // Sync the visible editor's value to the underlying
            // <textarea>. toTextArea() also unmounts the editor, but
            // that's fine — the form is about to submit.
            var ta = document.getElementById(textAreaId);
            if (ta) ta.value = easyMDE.value();
            detachEasyMDE();
        }
        markdownToHtml(textAreaId);

        // Markdown output is already <p>/<br>-aware HTML — the
        // server's addbreaks pass would otherwise insert spurious
        // <br> tags between block elements. Force the preformatted
        // flag so the server skips that pass.
        var fmt = document.getElementById('event_format');
        if (fmt && !fmt.checked) fmt.checked = true;
    };
})();
