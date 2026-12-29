// Rich-text editor glue — TinyMCE 7 replacement for the legacy FCKeditor 2.x.
//
// The surrounding page (weblib.pl entry_form) still calls useRichText /
// usePlainText / convert_post / convert_to_draft with the textarea id as the
// first arg, so we keep those entry points. Everything else behind this
// wall is new.
//
// IJ has custom inline/block tags that must survive the round-trip
// textarea <-> editor:
//
//   <lj-cut text="...">…</lj-cut>     block
//   <lj-poll …>…</lj-poll>            block
//   <lj-raw>…</lj-raw>                block
//   <lj-embed id="N">…</lj-embed>     block
//   <lj-template name="video">URL</lj-template>   inline
//   <lj user="username">              inline   (legacy non-hyphenated form)
//
// HTML5 lets any hyphenated element name be a valid custom element, so
// TinyMCE — given `custom_elements` + matching `extended_valid_elements`
// — will preserve `<lj-cut>`, `<lj-user>`, etc. verbatim through parse
// and serialize. No div-proxy round-trip needed.
//
// The legacy `<lj user="x">` form is the odd one out: HTML5 won't treat
// the bare `lj` as a custom element (no hyphen). On load we rewrite it
// to `<lj-user user="x">`; on save we convert back to `<lj user="x">`
// so stored markup stays exactly what the renderer expects.

(function () {
    var INSTANCE_ID = null; // textarea id that TinyMCE is currently attached to
    var STAT_PREFIX = '';   // for static asset paths (smileys, icons)

    // Which editor the user last asked for: 'rich' or 'plain'.
    //
    // tinymce.init() is asynchronous — the instance is registered with
    // tinymce.get() immediately but takes ~150ms+ (much longer on a cold
    // cache; tinymce.min.js is the last script in <head>) to actually
    // render. Accounts whose `entry_editor` prop is 'rich' get
    // useRichText() fired from init_update_bml on every page load, so
    // any click on the HTML / Markdown tab inside that window raced the
    // init and left the form in an inconsistent state: the tabs said
    // HTML, the RTE was on screen, switched_rte_on was '0', and so
    // convert_post() skipped the flush and the form POSTed an empty
    // `event` ("Must provide entry text."). Recording the *intent* here
    // lets the init callback stand down if it lost the race.
    var DESIRED_MODE = 'plain';

    // Match a single user attribute value in any of the forms:
    //   user="x"      double-quoted
    //   user='x'      single-quoted
    //   user=x        unquoted   (legacy hand-typed)
    var USER_ATTR_RE = /\buser=(?:"([\w-]+?)"|'([\w-]+?)'|([\w-]+))/i;

    // <lj-embed> is a holding tank for raw embed code (YouTube iframes,
    // Twitter <script>, etc.) that the server-side renderer processes
    // later. TinyMCE's sanitizer would otherwise strip <script>,
    // rewrite <iframe> attrs, and corrupt anything it doesn't recognise.
    //
    // We render the source as a visible <pre> inside the lj-embed
    // box so authors can read what they pasted and edit it inline.
    // The pre's text content IS the source of truth on save — its
    // entity-escaped contents decode back to the raw embed code.
    // Wrapping in <pre> keeps line breaks inside the source intact
    // and gives TinyMCE a recognised container that survives parse
    // / re-serialise without text munging.
    var EMBED_PRE_CLASS = 'ljembed-source';

    // HTML-encode user-supplied embed code so it appears as literal
    // text in the editor (no nested parsing) and survives serialize
    // round-trips inside the <pre>.
    function escapeForText(s) {
        return (s || '')
            .replace(/&/g, '&amp;')
            .replace(/</g, '&lt;')
            .replace(/>/g, '&gt;');
    }

    // Reverse of escapeForText, plus the entity forms TinyMCE may
    // emit when re-serialising attribute-style entities in text
    // nodes. &amp; LAST so we don't double-decode.
    function unescapeFromText(s) {
        return (s || '')
            .replace(/&quot;/g, '"')
            .replace(/&#39;/g, "'")
            .replace(/&lt;/g, '<')
            .replace(/&gt;/g, '>')
            .replace(/&nbsp;/g, ' ')
            .replace(/&amp;/g, '&');
    }

    // Wrap a block of HTML with a trailing empty paragraph so the
    // cursor has somewhere to land outside the block. Without this,
    // inserting an lj-cut or lj-embed at the end of the document
    // leaves the cursor trapped inside, and there's no way to add
    // more content below.
    function blockWithExitParagraph(blockHtml) {
        return blockHtml + '<p>&nbsp;</p>';
    }

    // Stored markup → editor-friendly markup.
    // The legacy stored token is `<lj user=username>` (any quote style,
    // open-only, no closing). HTML5 won't treat the bare `<lj>` as a
    // custom element (must be hyphenated), so we upgrade to
    // `<lj-user user="x">x</lj-user>` for the lifetime of the edit
    // session, then collapse on save.
    function ljTagsToHTML(src) {
        if (!src) return '';
        // Encode lj-embed bodies BEFORE any other transformation so the
        // inner raw HTML can't get accidentally rewritten as lj-user etc.
        // Both `<lj-embed>body</lj-embed>` and `<lj-embed id="N" />`
        // self-closing forms (post-server-roundtrip) reach this path on
        // edit; only the open-body variant has a payload to encode.
        var out = src.replace(/<lj-embed\b([^>]*)>([\s\S]*?)<\/lj-embed>/gi, function (whole, attrs, body) {
            // Already encoded? Skip — re-encoding would double-escape entities.
            if (body.indexOf('class="' + EMBED_PRE_CLASS + '"') !== -1) {
                return whole;
            }
            return '<lj-embed' + attrs + '><pre class="' + EMBED_PRE_CLASS + '">' +
                   escapeForText(body.replace(/^\s+|\s+$/g, '')) +
                   '</pre></lj-embed>';
        });
        return out.replace(/<lj\s+([^>]*?)\/?>/gi, function (whole, attrs) {
            var m = attrs.match(USER_ATTR_RE);
            if (!m) return whole;       // not <lj user=...>, leave alone
            var u = m[1] || m[2] || m[3];
            return '<lj-user user="' + u + '">' + u + '</lj-user>';
        });
    }

    // Editor markup → stored markup. Collapse any form of <lj-user> back
    // to the legacy `<lj user="…">` token, regardless of how TinyMCE
    // chose to serialize it (with body and close, self-closing, with
    // extra attributes like data-mce-bogus, with single/double/no quotes).
    function htmlToLjTags(src) {
        if (!src) return '';
        var out = src;
        // 0) Decode lj-embed bodies FIRST so subsequent regex passes don't
        //    poke at the visible source. The raw payload lives in a
        //    <pre class="ljembed-source"> inside the lj-embed body —
        //    its serialized text content is the entity-escaped raw HTML.
        //    Decode entities and unwrap the pre.
        out = out.replace(/<lj-embed\b([^>]*)>([\s\S]*?)<\/lj-embed>/gi, function (whole, attrs, body) {
            var m = body.match(/<pre\b[^>]*class="[^"]*\bljembed-source\b[^"]*"[^>]*>([\s\S]*?)<\/pre>/i);
            if (m) {
                return '<lj-embed' + attrs + '>' + unescapeFromText(m[1]) + '</lj-embed>';
            }
            return whole; // already in stored form, or otherwise unrecognised — leave alone
        });
        // 1) <lj-user user=...>…</lj-user>  (open + body + close)
        out = out.replace(/<lj-user\b([^>]*)>[\s\S]*?<\/lj-user>/gi, function (whole, attrs) {
            var m = attrs.match(USER_ATTR_RE);
            if (!m) return whole;
            var u = m[1] || m[2] || m[3];
            return '<lj user="' + u + '">';
        });
        // 2) <lj-user user=... />  (self-closing) — fallback
        out = out.replace(/<lj-user\b([^>]*?)\/?>/gi, function (whole, attrs) {
            var m = attrs.match(USER_ATTR_RE);
            if (!m) return whole;
            var u = m[1] || m[2] || m[3];
            return '<lj user="' + u + '">';
        });
        // poll round-trip hook provided by entry.js (legacy)
        if (typeof convert_poll_to_ljtags === 'function') {
            out = convert_poll_to_ljtags(out, true);
        }
        return out;
    }

    // core.js extends Object.prototype with four enumerable methods —
    // `extend`, `override`, `init`, `destroy` — to support LJ's
    // homegrown Class system. Two libraries on the entry form trip on
    // them via `for (key in obj)` loops that don't filter via
    // hasOwnProperty:
    //   - TinyMCE reads inherited `init` / `destroy` as event-handler
    //     arrays and crashes on a subsequent spread ("t is not
    //     iterable").
    //   - EasyMDE iterates an options.shortcuts hash and treats each
    //     key's value as a string, calling fixShortcut(value) which
    //     does value.replace(...). For inherited entries the value is
    //     a Function, throwing "e.replace is not a function".
    //
    // Make all four non-enumerable so `for...in` skips them. They're
    // still callable (property still exists on the prototype with the
    // same value), so LJ's Class system continues to work — only its
    // visibility to enumeration loops changes. Has to run BEFORE any
    // third-party library on this page that does `for in`.
    // Make this callable so the markdown_editor / rich-text-init paths
    // can re-run it right before they instantiate a third-party editor —
    // some browser extensions (DuckDuckGo Privacy Essentials etc.)
    // inject `Object.prototype.toJSON` *after* the page's own scripts
    // run, and we need the depollute to still be in effect at editor
    // init time.
    window.__lj_depollute = function depollutePrototype() {
        // Two flavors of pollution to scrub:
        //
        //   DELETE: TinyMCE 7's EventDispatcher accesses `bindings.init`
        //   and `bindings.destroy` directly by property name. Inherited
        //   functions are read as if they were existing handler arrays,
        //   and the subsequent spread throws "t is not iterable". Non-
        //   enumerable doesn't help here — the property still exists
        //   on direct access. We have to actually remove these entirely.
        //   Safe because LJ's Class system mostly defines its own init
        //   per-class; the Object.prototype.init = Function.stub
        //   fallback is only used by degenerate "subclass without its
        //   own init" cases.
        //
        //   NON-ENUMERABLE: any other inherited property that surfaces
        //   via for-in (LJ's extend/override on Object.prototype, the
        //   Array.prototype utility methods, an extension-injected
        //   toJSON, etc.). We can't delete Object.prototype.extend or
        //   override because LJ's Class system actively uses them.
        //   Hiding from for-in is enough — for-in is the only path
        //   third-party libs use to enumerate.
        var hideObj = ['extend', 'override', 'toJSON'];
        var hideArr = ['copy', 'first', 'fitIndex', 'scramble',
                       'add', 'remove', 'toJSON'];
        var del     = ['init', 'destroy'];

        function makeNonEnum(proto, key) {
            try {
                if (Object.prototype.hasOwnProperty.call(proto, key)) {
                    var val = proto[key];
                    Object.defineProperty(proto, key, {
                        value:        val,
                        enumerable:   false,
                        writable:     true,
                        configurable: true
                    });
                }
            } catch (e) {
                try { delete proto[key]; } catch (e2) {}
            }
        }
        function purge(proto, key) {
            try { delete proto[key]; } catch (e) {}
        }

        hideObj.forEach(function (k) { makeNonEnum(Object.prototype, k); });
        hideArr.forEach(function (k) { makeNonEnum(Array.prototype,  k); });
        del.forEach(    function (k) { purge(Object.prototype, k); });

        // Verify: nothing should leak from a plain object or array
        // for-in loop, and bindings.init shouldn't resolve to a
        // function (TinyMCE's failure mode).
        var leaks = [];
        for (var k1 in {})  leaks.push('obj:' + k1);
        for (var k2 in []) leaks.push('arr:' + k2);
        if ('init' in {}) leaks.push('init-still-exists');
        if (leaks.length && window.console && console.warn) {
            console.warn('[rte.js] Prototype pollution still leaking:', leaks);
        }
    };
    // Run once at script load.
    window.__lj_depollute();

    // Public API expected by entry form — keep the names stable.
    window.useRichText = function (textAreaId, statPrefix) {
        if (typeof tinymce === 'undefined') return false;
        DESIRED_MODE = 'rich';
        STAT_PREFIX = statPrefix || '';

        // UI chrome toggles (match old behavior)
        var insobj = document.getElementById('insobj');
        var jrich  = document.getElementById('jrich');
        var jplain = document.getElementById('jplain');
        var html_tools = document.getElementById('htmltools');
        if (insobj) insobj.className = 'on';
        if (jrich)  jrich.className = 'on';
        if (jplain) jplain.className = '';
        if (html_tools) html_tools.style.display = 'none';

        var ta = document.getElementById(textAreaId);
        if (!ta) return false;

        // Stage textarea contents with lj-user upgraded
        ta.value = ljTagsToHTML(ta.value);

        // If already initialized, just reveal. An instance that exists
        // but hasn't finished rendering yet is left alone — its own init
        // callback sees DESIRED_MODE === 'rich' and reveals itself, and
        // show()/setContent() on a half-built editor is not safe.
        var existing = tinymce.get(textAreaId);
        if (existing) {
            if (existing.initialized) {
                existing.show();
                existing.setContent(ta.value);
            }
            var switched = document.getElementById('switched_rte_on');
            if (switched) switched.value = '1';
            return false;
        }

        // Re-depollute Object.prototype right before TinyMCE init.
        // Browser extensions (DDG Privacy Essentials etc.) sometimes
        // inject toJSON after page load, after rte.js's IIFE-time
        // depollute has already run.
        if (window.__lj_depollute) window.__lj_depollute();

        // The dark color mode (LJ::ColorMode) announces itself with a
        // color-scheme meta tag; match it so the editor isn't a white box.
        // "light dark" means the page follows the device, so ask it.
        var schemeMeta = document.querySelector('meta[name="color-scheme"]');
        var schemes = ((schemeMeta && schemeMeta.getAttribute('content')) || '').split(/\s+/);
        var dark = schemes.indexOf('dark') !== -1 &&
            (schemes.indexOf('light') === -1 ||
             !!(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches));

        // Match the writing area to the HTML and Markdown editors, which
        // colormode-dark.css paints from the same --cm-* tokens.
        var cmTokens = '';
        if (dark && window.getComputedStyle) {
            var rootStyle = window.getComputedStyle(document.documentElement);
            var tok = function (n) { return (rootStyle.getPropertyValue('--cm-' + n) || '').trim(); };
            if (tok('input-bg')) {
                cmTokens = 'html,body{background:' + tok('input-bg') + ';color:' + tok('input-fg') + ';}' +
                    'a{color:' + tok('link') + ';}';
            }
        }

        tinymce.init({
            selector: '#' + textAreaId,
            skin: dark ? 'oxide-dark' : 'oxide',
            content_css: dark ? 'dark' : 'default',
            license_key: 'gpl',
            height: 400,
            menubar: false,
            // The `image` plugin's dialog is URL-only by default — the
            // upload tab only appears when `images_upload_url` or
            // `file_picker_callback` is set, and we set neither because
            // IJ doesn't host user images yet. Authors paste an image
            // URL and TinyMCE inserts a plain <img>.
            plugins: 'lists link image code emoticons charmap searchreplace wordcount',
            toolbar: 'undo redo | bold italic underline strikethrough | bullist numlist | link image | ljcut ljuser ljembed ljpoll | emoticons charmap | code',
            // Leave URLs exactly as the author wrote them. By default
            // TinyMCE rewrites same-host absolute URLs into relative
            // ones — but the editor lives on www.insanejournal.com
            // while the entry will eventually be served from
            // username.insanejournal.com, so a "relative" rewrite
            // produces the wrong path entirely. The combination of
            // convert_urls: false + relative_urls: false +
            // remove_script_host: false is the documented "don't
            // touch any URL" setting.
            convert_urls: false,
            relative_urls: false,
            remove_script_host: false,
            // Force every non-ASCII character (text content AND
            // attribute values, including CSS strings inside `style`)
            // to be serialized as a `&#NNN;` numeric reference. Without
            // this TinyMCE 7's default ('named' encoding) emits a mix
            // of named entities and literal UTF-8 bytes — and our
            // server-side path mangles those bytes for BMP chars in
            // style-attribute contexts (a multi-byte UTF-8 sequence
            // gets split, leaving an invalid lone byte that browsers
            // render as U+FFFD). Numeric refs stay pure ASCII end-to-
            // end; the browser decodes them into the proper Unicode
            // chars at render time, which means CSS sees the right
            // NBSP / arrow / etc. in `list-style-type` strings.
            // Tracking the byte-mangler itself is a separate larger
            // bug (predates TinyMCE).
            entity_encoding: 'numeric',
            // Tell TinyMCE about our custom elements so the parser doesn't
            // strip them. `~` prefix marks inline elements; the rest are
            // treated as block. This is the key bit that makes <lj-cut>
            // etc. survive round-trip as themselves rather than div proxies.
            custom_elements: 'lj-cut,lj-poll,lj-raw,lj-embed,~lj-user,~lj-template',
            // Allow attributes on each. Without this TinyMCE strips the
            // custom attributes on serialize even though it kept the tag.
            extended_valid_elements:
                'lj-cut[text],' +
                'lj-poll[name|whovote|whoview|id],' +
                'lj-pq[type|size|maxlength|from|to|by],' +
                'lj-pi,' +
                'lj-raw,' +
                'lj-embed[id],' +
                'lj-user[user|name],' +
                'lj-template[name]',
            // Visual styling inside the editor only — these styles never
            // ship to the rendered post; they just help the author see
            // where the structural tags are while editing.
            content_style:
                'lj-cut{display:block;border:1px dashed #888;padding:4px;margin:6px 0;background:#f7f7f0;}' +
                'lj-cut::before{content:"-- cut" attr(text) " --";display:block;font-size:.85em;color:#666;}' +
                'lj-user{display:inline-block;background:#eef;padding:0 3px;border:1px solid #99c;}' +
                'lj-raw,lj-embed{display:block;border:1px dotted #999;padding:4px;margin:6px 0;}' +
                'lj-embed::before{content:"embed";display:block;font-size:.85em;color:#666;margin-bottom:2px;}' +
                'lj-embed pre.ljembed-source{margin:0;padding:6px;background:#f6f6f6;border:1px solid #ddd;font-family:Menlo,Consolas,"Courier New",monospace;font-size:.85em;white-space:pre-wrap;word-break:break-all;}' +
                'lj-template{display:inline-block;padding:2px 6px;background:#000;color:#fff;}' +
                'lj-poll{display:block;border:2px solid #88a;padding:8px;margin:6px 0;background:#f0f0ff;}' +
                (dark ?
                    'lj-cut{background:#2a2a24;}lj-cut::before,lj-embed::before{color:#bbb;}' +
                    'lj-user{background:#2a2a40;border-color:#668;}' +
                    'lj-embed pre.ljembed-source{background:#222;border-color:#444;}' +
                    'lj-poll{background:#22223a;}' + cmTokens
                : ''),
            setup: function (editor) {
                editor.ui.registry.addButton('ljcut', {
                    text: 'lj-cut',
                    tooltip: 'Insert cut tag',
                    onAction: function () {
                        editor.windowManager.open({
                            title: 'Insert lj-cut',
                            body: {
                                type: 'panel',
                                items: [{ type: 'input', name: 'label', label: 'Link text (optional)' }]
                            },
                            buttons: [
                                { type: 'cancel', text: 'Cancel' },
                                { type: 'submit', text: 'Insert', primary: true }
                            ],
                            initialData: { label: '' },
                            onSubmit: function (api) {
                                var data = api.getData();
                                var sel = editor.selection.getContent({ format: 'html' }) || '[ content behind cut ]';
                                var label = (data.label || '').replace(/"/g, '&quot;');
                                var html = label
                                    ? '<lj-cut text="' + label + '">' + sel + '</lj-cut>'
                                    : '<lj-cut>' + sel + '</lj-cut>';
                                editor.insertContent(blockWithExitParagraph(html));
                                api.close();
                            }
                        });
                    }
                });
                editor.ui.registry.addButton('ljuser', {
                    text: 'lj-user',
                    tooltip: 'Link to a journal',
                    onAction: function () {
                        editor.windowManager.open({
                            title: 'Link to user',
                            body: {
                                type: 'panel',
                                items: [{ type: 'input', name: 'username', label: 'Username' }]
                            },
                            buttons: [
                                { type: 'cancel', text: 'Cancel' },
                                { type: 'submit', text: 'Insert', primary: true }
                            ],
                            initialData: { username: '' },
                            onSubmit: function (api) {
                                var data = api.getData();
                                if (!data.username || !/^\w+$/.test(data.username)) {
                                    api.close();
                                    return;
                                }
                                editor.insertContent(
                                    '<lj-user user="' + data.username + '">' + data.username + '</lj-user>&nbsp;'
                                );
                                api.close();
                            }
                        });
                    }
                });
                editor.ui.registry.addButton('ljpoll', {
                    text: 'poll',
                    tooltip: 'Insert poll (opens in new window)',
                    onAction: function () {
                        var url = (window.Site && window.Site.siteroot ? window.Site.siteroot : '') + '/tools/fck_poll.bml';
                        window.open(url, 'ljpoll', 'width=640,height=600,scrollbars=yes,resizable=yes');
                    }
                });
                editor.ui.registry.addButton('ljembed', {
                    text: 'embed',
                    tooltip: 'Insert embedded content (paste embed code from YouTube, etc.)',
                    onAction: function () {
                        editor.windowManager.open({
                            title: 'Insert Embedded Content',
                            size: 'medium',
                            body: {
                                type: 'panel',
                                items: [
                                    {
                                        type: 'htmlpanel',
                                        html: '<p style="margin:0 0 8px 0;color:#555;">' +
                                              'Paste the embed code from the source site (YouTube, Vimeo, ' +
                                              'Twitter, etc.) below.</p>'
                                    },
                                    {
                                        type: 'textarea',
                                        name: 'embed',
                                        label: 'Embed code',
                                        maximized: true
                                    }
                                ]
                            },
                            buttons: [
                                { type: 'cancel', text: 'Cancel' },
                                { type: 'submit', text: 'Insert', primary: true }
                            ],
                            initialData: { embed: '' },
                            onSubmit: function (api) {
                                var data = api.getData();
                                var raw = (data.embed || '').trim();
                                if (!raw) { api.close(); return; }
                                editor.insertContent(blockWithExitParagraph(
                                    '<lj-embed><pre class="' + EMBED_PRE_CLASS + '">' +
                                    escapeForText(raw) +
                                    '</pre></lj-embed>'
                                ));
                                api.close();
                            }
                        });
                    }
                });
            },
            // TinyMCE 7's `SaveContent` event no longer accepts mutation
            // of `e.content` (the serializer has already produced the
            // string by the time the event fires). The right hook for
            // transforming output is a serializer node filter, which
            // runs while the AST is still mutable. We register one for
            // `lj-user` that swaps each node for a bare `<lj>` element
            // with `user=` attribute and `shortEnded=true` so the
            // serializer emits `<lj user="…" />` (the `/` is harmless;
            // BML's <lj user> handler matches on the open tag and ignores
            // any self-close).
            init_instance_callback: function (editor) {
                // Did a tab click beat us here? If the user asked for
                // HTML or Markdown while this init was in flight, tear
                // the editor back down instead of stealing the textarea
                // out from under whatever now owns it. The value is
                // snapshotted first because remove() runs editor.save(),
                // which would overwrite the textarea with this editor's
                // empty content.
                if (DESIRED_MODE !== 'rich') {
                    var standdownEl = editor.getElement && editor.getElement();
                    var keepValue   = standdownEl ? standdownEl.value : null;
                    // Deferred: removing an editor from inside its own
                    // init callback re-enters TinyMCE's setup path.
                    setTimeout(function () {
                        // remove() restores the display TinyMCE captured
                        // before it hid the textarea — don't snapshot it
                        // here, by now it reads 'none'.
                        try { editor.remove(); } catch (e) { /* already gone */ }
                        if (!standdownEl) return;
                        if (keepValue !== null) standdownEl.value = keepValue;
                        // ...unless another editor took the element over
                        // in the meantime. EasyMDE hides the textarea and
                        // renders its own pane in a wrapper around it.
                        if (standdownEl.closest && standdownEl.closest('.EasyMDEContainer')) {
                            standdownEl.style.display = 'none';
                        }
                    }, 0);
                    return;
                }

                INSTANCE_ID = textAreaId;

                // The proper TinyMCE 7 hook for "what lands in the
                // textarea on submit/save" is to wrap editor.save itself
                // — the SaveContent event no longer permits content
                // mutation, and serializer node filters can't emit a
                // start-tag-only `<lj user="x">` (the parser thinks it's
                // a normal element and pairs it with `</lj>`).
                //
                // So: let the editor do its normal save, then pass the
                // resulting textarea contents through htmlToLjTags +
                // a final cleanup that strips any `</lj>` close tags
                // and `<lj …/>` self-close slashes the serializer added.
                var origSave = editor.save.bind(editor);
                editor.save = function (opts) {
                    var rv = origSave(opts);
                    var ta = editor.getElement && editor.getElement();
                    if (ta && typeof ta.value === 'string') {
                        ta.value = htmlToLjTags(ta.value)
                            .replace(/<lj\s+([^>]*?)\s*\/>/gi, '<lj $1>')
                            .replace(/<lj\s+([^>]*?)>\s*<\/lj>/gi, '<lj $1>');
                    }
                    return rv;
                };
            }
        });

        var switched = document.getElementById('switched_rte_on');
        if (switched) switched.value = '1';
        return false;
    };

    window.usePlainText = function (textAreaId) {
        DESIRED_MODE = 'plain';
        var ed = (typeof tinymce !== 'undefined') ? tinymce.get(textAreaId) : null;
        var ta = document.getElementById(textAreaId);

        // Only drain a *live* editor. Mid-init the instance exists but
        // holds nothing, so getContent() returns '' — draining it here
        // wiped whatever the user (or an error re-render, or a restored
        // draft) had already put in the textarea.
        if (ed && !ed.initialized) ed = null;

        if (ed && ta) {
            var html = ed.getContent({ format: 'html' });
            html = htmlToLjTags(html);
            if (document.getElementById('event_format') && !document.getElementById('event_format').checked) {
                html = html.replace(/<br\s*\/?>/g, '\n')
                           .replace(/<p>([\s\S]*?)<\/p>/g, '$1\n')
                           .replace(/&nbsp;/g, ' ');
            }
            ta.value = html;
            ed.hide();
        }

        var insobj = document.getElementById('insobj');
        var jrich  = document.getElementById('jrich');
        var jplain = document.getElementById('jplain');
        var html_tools = document.getElementById('htmltools');
        if (insobj) insobj.className = '';
        if (jrich)  jrich.className = '';
        if (jplain) jplain.className = 'on';
        if (html_tools) html_tools.style.display = 'block';

        var switched = document.getElementById('switched_rte_on');
        if (switched) switched.value = '0';
        return false;
    };

    // Is a rendered TinyMCE instance actually on screen owning the
    // content? This — not the switched_rte_on hidden field — is the
    // real answer to "where does the entry body live right now".
    // Keying the submit-time flush off the flag alone meant any desync
    // between the two silently posted an empty entry.
    function rteIsLive(textAreaId) {
        if (typeof tinymce === 'undefined') return null;
        var ed = tinymce.get(textAreaId);
        if (!ed || !ed.initialized || ed.isHidden()) return null;
        return ed;
    }

    // Called right before form submit to flush editor content back into the textarea.
    window.convert_post = function (textAreaId) {
        var ed = rteIsLive(textAreaId);
        var ta = document.getElementById(textAreaId);
        if (!ed || !ta) return;
        // Keep the flag honest: the server reads switched_rte_on to set
        // used_rte / opt_preformatted, and this content did come out of
        // the RTE as <p>-formatted HTML.
        var switched = document.getElementById('switched_rte_on');
        if (switched) switched.value = '1';
        var html = ed.getContent({ format: 'html' });
        ta.value = htmlToLjTags(html);
    };

    window.convert_to_draft = function (html) {
        return rteIsLive(INSTANCE_ID || 'draft') ? htmlToLjTags(html) : html;
    };

    // Legacy no-op kept for callers that might still reference it.
    window.LJUser = function () {};
})();
