/* editpics2.js — modern Manage Pictures page.
 *
 * Hydrates the static skeleton in editpics2.bml into a live editor:
 *
 *   - GET    /__rpc_userpics_list   paginated/filterable list
 *   - POST   /__rpc_userpic_save    inline keyword/comment edit
 *   - POST   /__rpc_userpic_delete  per-pic delete button
 *   - POST   /__rpc_userpic_default radio-style "default" picker
 *   - POST   /__rpc_userpic_upload  one upload per file
 *
 * Uses fetch() with form-encoded bodies — talks to the same BML
 * endpoints the rest of the site uses, no JSON request bodies.
 *
 * Styled via stc/editpics2.css. CSS variables there match the
 * userpic-picker palette so the page tracks the active site scheme.
 */

(function () {
    'use strict';

    // EditPics2Config is set by an inline <script> in the body; this
    // file is loaded from <head> via need_res, so the IIFE itself
    // runs before the body's bootstrap. Hold off reading config until
    // init() — by then DOMContentLoaded has fired and the body's
    // inline script has already executed.
    var cfg;

    // ---------------------------------------------------------------
    // tiny helpers
    // ---------------------------------------------------------------

    function $id(id)         { return document.getElementById(id); }
    function el(tag, props)  {
        var node = document.createElement(tag);
        if (props) for (var k in props) {
            // hasOwnProperty filter — see comment on `form()` above.
            if (!Object.prototype.hasOwnProperty.call(props, k)) continue;
            if (k === 'class')      node.className = props[k];
            else if (k === 'text')  node.textContent = props[k];
            else if (k === 'html')  node.innerHTML = props[k];
            else if (k.indexOf('on') === 0) node.addEventListener(k.slice(2), props[k]);
            else                    node.setAttribute(k, props[k]);
        }
        return node;
    }
    function clear(node)     { while (node.firstChild) node.removeChild(node.firstChild); }
    function escAttr(s)      { return String(s == null ? '' : s).replace(/"/g, '&quot;').replace(/&/g, '&amp;'); }

    // Form-encoded body for fetch. Avoids URLSearchParams quirks
    // on older mobile browsers. hasOwnProperty filter is required:
    // core.js installs `extend` / `override` on Object.prototype as
    // enumerable own properties, so a naked `for..in` over a literal
    // `{authas: 'foo'}` would otherwise also serialize the inherited
    // function references — yes, into the actual URL — every request.
    function form(params) {
        var parts = [];
        for (var k in params) {
            if (!Object.prototype.hasOwnProperty.call(params, k)) continue;
            if (params[k] === undefined || params[k] === null) continue;
            parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(params[k]));
        }
        return parts.join('&');
    }

    // Parse a fetch Response, tolerating non-JSON bodies (Cloudflare
    // 429/5xx HTML interstitials, apache error pages, etc.). The
    // upload pipeline fires uploads back-to-back so any throttling at
    // the edge surfaces as a stream of 429s — historically the JS just
    // tried `r.json()` and threw "syntax error" on the HTML body,
    // which the user saw as a cryptic per-row status. Map those cases
    // to structured `{ok:false, …}` so callers can show a useful
    // message and (for uploads) retry instead of dying.
    function readJSON(r) {
        if (r.status === 429 || r.status === 503) {
            return { ok: false, rateLimited: true, status: r.status,
                     error: 'rate limited (HTTP ' + r.status + ')' };
        }
        return r.text().then(function (body) {
            try {
                return JSON.parse(body);
            } catch (e) {
                return { ok: false, status: r.status,
                         error: 'server returned non-JSON (HTTP ' + r.status + ')' };
            }
        });
    }

    function rpcGET(path, params) {
        var url = path + (params ? '?' + form(params) : '');
        return fetch(url, { credentials: 'same-origin' }).then(readJSON);
    }

    function rpcPOST(path, params) {
        var body = form(params);
        return fetch(path, {
            method: 'POST',
            credentials: 'same-origin',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
            body: body,
        }).then(readJSON);
    }

    function rpcUpload(path, file, extra) {
        // Multipart form because the endpoint goes through
        // BML::parse_multipart which only knows the standard form
        // encoding.
        var fd = new FormData();
        fd.append('lj_form_auth', cfg.formAuth);
        if (cfg.authas) fd.append('authas', cfg.authas);
        fd.append('file', file, file.name);
        if (extra) for (var k in extra) {
            if (!Object.prototype.hasOwnProperty.call(extra, k)) continue;
            fd.append(k, extra[k]);
        }

        // Pass form_auth in the URL too so the endpoint can refuse
        // CSRF-less requests BEFORE parse_multipart eats up to
        // max_allowed_bytes of memory. Body-borne token is checked
        // again after parse_multipart as a second line of defence.
        var url = path + '?lj_form_auth=' + encodeURIComponent(cfg.formAuth);

        return fetch(url, {
            method: 'POST',
            credentials: 'same-origin',
            body: fd,
        }).then(readJSON);
    }

    // ---------------------------------------------------------------
    // app state
    // ---------------------------------------------------------------

    var STATE = {
        page:       1,
        pageSize:   25,
        q:          '',
        pics:       [],
        total:      0,
        totalRaw:   0,
        totalPages: 1,
        defaultPicid: 0,
        loading:    false,
        // saved per-pic editing state ({picid: {keywords, comment}})
        // so the row reflects in-flight edits while we wait on the
        // server.
        rowState:   {},
        // picids the user has ticked for bulk actions. Cleared on
        // every list refetch so we don't carry phantom selections
        // across page changes. Object.create(null) so a `for..in`
        // doesn't pick up Object.prototype.extend / .override that
        // core.js installs enumerably (the rte.js depollute hides
        // them, but only on pages that load rte.js — this one
        // doesn't).
        selected:   Object.create(null),
    };

    var PAGE_SIZE_KEY = 'ij_editpics2_page_size';
    function readPageSizePref() {
        try {
            var raw = window.localStorage.getItem(PAGE_SIZE_KEY);
            if (raw === 'all') return 'all';
            var n = parseInt(raw, 10);
            if ([10, 25, 50, 100, 250].indexOf(n) >= 0) return n;
        } catch (e) {}
        return 25;
    }
    function writePageSizePref(v) {
        try { window.localStorage.setItem(PAGE_SIZE_KEY, String(v)); } catch (e) {}
    }

    // ---------------------------------------------------------------
    // list / fetch
    // ---------------------------------------------------------------

    function fetchList() {
        STATE.loading = true;
        setStatus('Loading…');
        // Selections only make sense for pics currently on screen —
        // any pic the user picked on a previous page won't be in the
        // upcoming render, and we don't want a stale tick to count
        // against a bulk action they can't see.
        STATE.selected = Object.create(null);
        return rpcGET('/__rpc_userpics_list', {
            authas:        cfg.authas,
            page:          STATE.page,
            pagesize:      STATE.pageSize,
            q:             STATE.q,
            // The endpoint requires lj_form_auth when authas !=
            // remote (community moderation, shared accounts). For
            // self-list it's ignored. Always send to keep the call
            // site simple.
            lj_form_auth:  cfg.formAuth,
            auth_token:    (window.Site && Site.rpc_auth && Site.rpc_auth.userpics_list) || '',
        }).then(function (resp) {
            STATE.loading = false;
            if (!resp || !resp.ok) {
                setStatus('Error: ' + (resp && resp.error ? resp.error : 'unknown'));
                return;
            }
            STATE.pics         = resp.pics;
            STATE.total        = resp.total;
            STATE.totalRaw     = resp.totalRaw;
            STATE.page         = resp.page;
            STATE.totalPages   = resp.totalPages;
            STATE.defaultPicid = resp.defaultPicid;
            renderGrid();
            renderPagination();
            updateDropzoneHint();
            updateHeaderUserpic();
            setStatus('');
        }).catch(function (err) {
            STATE.loading = false;
            setStatus('Network error fetching list: ' + err);
        });
    }

    function setStatus(msg) {
        var s = $id('editpics2-status');
        if (s) s.textContent = msg || '';
    }

    // ---------------------------------------------------------------
    // grid rendering — one row per pic
    // ---------------------------------------------------------------

    function renderGrid() {
        var grid = $id('editpics2-grid');
        clear(grid);

        if (!STATE.pics.length) {
            var empty = el('div', { 'class': 'editpics2-empty' });
            if (STATE.totalRaw === 0) {
                empty.textContent = "You don't have any pictures yet. Drop one above to get started.";
            } else {
                empty.textContent = 'No pictures match the current search.';
            }
            grid.appendChild(empty);
            renderBulkBar();
            return;
        }

        STATE.pics.forEach(function (pic) { grid.appendChild(buildRow(pic)); });
        renderBulkBar();
        updateSelectAllBtn();
    }

    // ---------------------------------------------------------------
    // bulk selection
    // ---------------------------------------------------------------

    function selectedIds() {
        var ids = [];
        for (var k in STATE.selected) if (STATE.selected[k]) ids.push(parseInt(k, 10));
        return ids;
    }

    function renderBulkBar() {
        var bar = $id('editpics2-bulkbar');
        if (!bar) return;
        var ids = selectedIds();
        if (!ids.length) {
            bar.hidden = true;
            // Reset the count + status text on hide so anything
            // assistive (screen readers, the user reading via
            // computed style for whatever reason) sees a clean
            // state next time the bar comes back, not a stale
            // "3 selected" carried over.
            $id('editpics2-bulk-count').textContent = '';
            bulkStatus('');
            updateSelectAllBtn();
            return;
        }
        bar.hidden = false;
        $id('editpics2-bulk-count').textContent =
            ids.length + ' selected';
        // Disable buttons we can't usefully run (e.g. uploads
        // disabled in ljconfig).
        $id('editpics2-bulk-save').disabled = !!cfg.uploadsDisabled;
        $id('editpics2-bulk-delete').disabled = !!cfg.uploadsDisabled;
        updateSelectAllBtn();
    }

    function bulkClearSelection() {
        STATE.selected = Object.create(null);
        Array.prototype.forEach.call(
            document.querySelectorAll('.editpics2-card.is-selected'),
            function (card) {
                card.classList.remove('is-selected');
                var cb = card.querySelector('.editpics2-select');
                if (cb) cb.checked = false;
            }
        );
        renderBulkBar();
        bulkStatus('');
    }

    function bulkStatus(msg) {
        var s = $id('editpics2-bulk-status');
        if (s) s.textContent = msg || '';
    }

    // Compute a polite backoff (ms) given the number of consecutive
    // rate-limit hits this item has seen. Shared between bulkSave and
    // bulkDelete since both fire sequential RPCs that can trip
    // Cloudflare's 300/60s per-IP limit on a long batch.
    function rateLimitBackoff(attempt) {
        return Math.min(60000, 5000 * attempt);
    }
    var RATE_LIMIT_MAX_ATTEMPTS = 5;

    function bulkSave() {
        var ids = selectedIds();
        if (!ids.length) return;
        var done = 0, errors = 0;
        var attempts = {};   // picid -> consecutive 429 count
        bulkStatus('Saving 0 / ' + ids.length + '…');

        // Run sequentially so the row-replace logic in saveRow doesn't
        // race against itself across cards (each save replaces the
        // card node, which would invalidate concurrent queries).
        var i = 0;
        function next() {
            if (i >= ids.length) {
                bulkStatus(errors
                    ? ('Done — ' + (done - errors) + ' saved, ' + errors + ' failed.')
                    : ('Saved ' + done + '.'));
                setTimeout(function () { bulkStatus(''); }, 5000);
                return;
            }
            var picid = ids[i++];
            var card  = document.querySelector('.editpics2-card[data-picid="' + picid + '"]');
            if (!card) { next(); return; }
            var fields = readRowFields(card);
            rpcPOST('/__rpc_userpic_save', {
                picid:        picid,
                keywords:     fields.keywords,
                comment:      fields.comment,
                authas:       cfg.authas,
                lj_form_auth: cfg.formAuth,
            }).then(function (resp) {
                if (resp && resp.rateLimited) {
                    attempts[picid] = (attempts[picid] || 0) + 1;
                    if (attempts[picid] <= RATE_LIMIT_MAX_ATTEMPTS) {
                        var waitMs = rateLimitBackoff(attempts[picid]);
                        bulkStatus('Rate limited — pausing ' +
                            Math.round(waitMs / 1000) + 's then resuming (' +
                            done + ' / ' + ids.length + ')…');
                        rowStatus(picid, 'rate limited — retrying', 'pending');
                        i -= 1;  // requeue this picid
                        setTimeout(next, waitMs);
                        return;
                    }
                    // exhausted retries — fall through as a hard error
                }
                done += 1;
                if (!resp || !resp.ok) {
                    errors += 1;
                    rowStatus(picid, 'Bulk save: ' + (resp && resp.error || 'unknown'), 'error');
                } else {
                    var newCard = buildRow(resp.pic);
                    if (card.parentNode) card.parentNode.replaceChild(newCard, card);
                    for (var j = 0; j < STATE.pics.length; j++) {
                        if (STATE.pics[j].id === resp.pic.id) STATE.pics[j] = resp.pic;
                    }
                    rowStatus(resp.pic.id, 'Saved.', 'ok');
                    setTimeout(function () { rowStatus(resp.pic.id, ''); }, 4000);
                }
                bulkStatus('Saving ' + done + ' / ' + ids.length + '…');
                next();
            }).catch(function (err) {
                done += 1;
                errors += 1;
                rowStatus(picid, 'Bulk save network error: ' + err, 'error');
                next();
            });
        }
        next();
    }

    function bulkDelete() {
        var ids = selectedIds();
        if (!ids.length) return;
        if (!confirm('Delete ' + ids.length + ' picture'
                     + (ids.length === 1 ? '' : 's')
                     + '? This can\'t be undone.')) return;

        var done = 0, errors = 0;
        var attempts = {};   // picid -> consecutive 429 count
        bulkStatus('Deleting 0 / ' + ids.length + '…');

        var i = 0;
        function next() {
            if (i >= ids.length) {
                bulkStatus(errors
                    ? ('Done — ' + (done - errors) + ' deleted, ' + errors + ' failed.')
                    : ('Deleted ' + done + '.'));
                setTimeout(function () { bulkStatus(''); }, 5000);
                renderPagination();
                updateDropzoneHint();
                renderBulkBar();
                updateHeaderUserpic();
                if (!STATE.pics.length && STATE.page > 1) {
                    STATE.page -= 1;
                    fetchList();
                }
                return;
            }
            var picid = ids[i++];
            rpcPOST('/__rpc_userpic_delete', {
                picid:        picid,
                authas:       cfg.authas,
                lj_form_auth: cfg.formAuth,
            }).then(function (resp) {
                if (resp && resp.rateLimited) {
                    attempts[picid] = (attempts[picid] || 0) + 1;
                    if (attempts[picid] <= RATE_LIMIT_MAX_ATTEMPTS) {
                        var waitMs = rateLimitBackoff(attempts[picid]);
                        bulkStatus('Rate limited — pausing ' +
                            Math.round(waitMs / 1000) + 's then resuming (' +
                            done + ' / ' + ids.length + ')…');
                        rowStatus(picid, 'rate limited — retrying', 'pending');
                        i -= 1;  // requeue this picid
                        setTimeout(next, waitMs);
                        return;
                    }
                    // exhausted retries — fall through as a hard error
                }
                done += 1;
                if (!resp || !resp.ok) {
                    errors += 1;
                    rowStatus(picid, 'Bulk delete: ' + (resp && resp.error || 'unknown'), 'error');
                } else {
                    var card = document.querySelector('.editpics2-card[data-picid="' + picid + '"]');
                    if (card && card.parentNode) card.parentNode.removeChild(card);
                    STATE.pics    = STATE.pics.filter(function (p) { return p.id !== picid; });
                    STATE.total   -= 1;
                    STATE.totalRaw -= 1;
                    delete STATE.selected[picid];
                    // Server clears defaultpicid when the deleted pic
                    // was the user's default. Mirror that locally so
                    // the eventual updateHeaderUserpic() doesn't leave
                    // a now-404 image lingering in the page chrome.
                    if (STATE.defaultPicid === picid) STATE.defaultPicid = 0;
                }
                bulkStatus('Deleting ' + done + ' / ' + ids.length + '…');
                next();
            }).catch(function (err) {
                done += 1;
                errors += 1;
                rowStatus(picid, 'Bulk delete network error: ' + err, 'error');
                next();
            });
        }
        next();
    }

    function bindBulkBar() {
        var saveBtn  = $id('editpics2-bulk-save');
        var delBtn   = $id('editpics2-bulk-delete');
        var clearBtn = $id('editpics2-bulk-clear');
        if (saveBtn)  saveBtn.addEventListener('click', bulkSave);
        if (delBtn)   delBtn.addEventListener('click', bulkDelete);
        if (clearBtn) clearBtn.addEventListener('click', bulkClearSelection);

        var allBtn = $id('editpics2-selectall');
        if (allBtn) {
            allBtn.addEventListener('click', toggleSelectAllVisible);
        }
    }

    // Cards visible on the current page only — fetchList resets the
    // grid every page change, so iterating .editpics2-card naturally
    // skips pics on other pages we haven't fetched.
    function visibleCards() {
        return Array.prototype.slice.call(
            document.querySelectorAll('#editpics2-grid .editpics2-card')
        );
    }

    function allVisibleSelected() {
        var cards = visibleCards();
        if (!cards.length) return false;
        for (var i = 0; i < cards.length; i++) {
            var pid = parseInt(cards[i].getAttribute('data-picid'), 10);
            if (!STATE.selected[pid]) return false;
        }
        return true;
    }

    function toggleSelectAllVisible() {
        var cards = visibleCards();
        if (!cards.length) return;
        var selectAll = !allVisibleSelected();
        cards.forEach(function (card) {
            var pid = parseInt(card.getAttribute('data-picid'), 10);
            var cb  = card.querySelector('.editpics2-select');
            if (selectAll) {
                STATE.selected[pid] = true;
                if (cb) cb.checked = true;
                card.classList.add('is-selected');
            } else {
                delete STATE.selected[pid];
                if (cb) cb.checked = false;
                card.classList.remove('is-selected');
            }
        });
        renderBulkBar();
    }

    // Show/hide + relabel the Select-all button based on what's
    // currently in the grid. Called from renderGrid (after a
    // fetchList) and from renderBulkBar (after individual ticks).
    function updateSelectAllBtn() {
        var btn = $id('editpics2-selectall');
        if (!btn) return;
        var cards = visibleCards();
        if (!cards.length) {
            btn.hidden = true;
            return;
        }
        btn.hidden = false;
        btn.textContent = allVisibleSelected()
            ? 'Deselect all on page'
            : 'Select all on page';
    }

    function buildRow(pic) {
        // Each pic is a vertical card so the grid can flow them
        // into however many columns fit the viewport. Top-of-card
        // contains the thumbnail with overlay controls (selection
        // checkbox + default radio + inactive flag); bottom contains
        // the keyword/description fields stacked, then the per-pic
        // Save / Delete row + status line.
        var card = el('div', { 'class': 'editpics2-card', 'data-picid': pic.id });
        if (pic.is_default) card.classList.add('is-default');
        if (pic.state === 'I') card.classList.add('is-inactive');
        if (STATE.selected[pic.id]) card.classList.add('is-selected');

        // Thumbnail block (image + selection checkbox + default radio)
        var thumbWrap = el('div', { 'class': 'editpics2-thumb' });

        var sel = el('input', {
            type:  'checkbox',
            'class': 'editpics2-select',
            title: 'Select for bulk action',
            'aria-label': 'Select this picture',
        });
        sel.checked = !!STATE.selected[pic.id];
        sel.addEventListener('change', function () {
            if (sel.checked) STATE.selected[pic.id] = true;
            else delete STATE.selected[pic.id];
            card.classList.toggle('is-selected', sel.checked);
            renderBulkBar();
        });
        thumbWrap.appendChild(sel);

        var img = el('img', {
            'class': 'editpics2-thumb-img',
            src:    pic.url,
            width:  pic.width,
            height: pic.height,
            alt:    (pic.keywords[0] || ''),
        });
        thumbWrap.appendChild(img);

        // Default badge + radio (overlay top-right)
        var defLabel = el('label', { 'class': 'editpics2-default', title: 'Default userpic' });
        var defRadio = el('input', {
            type:  'radio',
            name:  'editpics2-default',
            value: pic.id,
        });
        if (pic.is_default) defRadio.checked = true;
        if (pic.state === 'I') defRadio.disabled = true;
        defRadio.addEventListener('change', function () {
            if (defRadio.checked) setDefault(pic.id);
        });
        defLabel.appendChild(defRadio);
        defLabel.appendChild(el('span', { 'class': 'editpics2-default-text', text: 'Default' }));
        thumbWrap.appendChild(defLabel);

        if (pic.state === 'I') {
            thumbWrap.appendChild(el('span', {
                'class': 'editpics2-flag editpics2-flag-inactive',
                text:    'Inactive',
            }));
        }

        card.appendChild(thumbWrap);

        // Keyword + description fields below the thumbnail
        var fields = el('div', { 'class': 'editpics2-fields' });
        fields.appendChild(buildField('Keywords', 'keywords', pic.keywords.join(', '), pic));
        if (cfg.supportsComments) {
            fields.appendChild(buildField('Description', 'comment', pic.comment || '', pic));
        }
        card.appendChild(fields);

        // Action row at the bottom
        var actions = el('div', { 'class': 'editpics2-actions' });

        var saveBtn = el('button', {
            type:    'button',
            'class': 'editpics2-savebtn',
            text:    'Save',
            onclick: function () { saveRow(pic.id, card); },
        });
        if (cfg.uploadsDisabled || pic.state === 'I') saveBtn.disabled = true;
        actions.appendChild(saveBtn);

        var delBtn = el('button', {
            type:    'button',
            'class': 'editpics2-delbtn',
            text:    'Delete',
            onclick: function () { deleteRow(pic.id, card); },
        });
        if (cfg.uploadsDisabled) delBtn.disabled = true;
        actions.appendChild(delBtn);

        card.appendChild(actions);

        var rowStatus = el('div', {
            'class': 'editpics2-rowstatus',
            id:      'editpics2-rowstatus-' + pic.id,
        });
        card.appendChild(rowStatus);

        return card;
    }

    function buildField(label, kind, value, pic) {
        var wrap = el('div', { 'class': 'editpics2-field editpics2-field-' + kind });
        var lbl  = el('label', { text: label, 'for': 'editpics2-' + kind + '-' + pic.id });
        var inp  = el('input', {
            type:  'text',
            id:    'editpics2-' + kind + '-' + pic.id,
            'data-kind': kind,
            value: value,
        });
        if (pic.state === 'I') inp.disabled = true;
        // Enter inside any field triggers Save for that row.
        inp.addEventListener('keydown', function (e) {
            if (e.key === 'Enter') {
                e.preventDefault();
                var card = inp.closest('.editpics2-card');
                if (card) saveRow(pic.id, card);
            }
        });
        wrap.appendChild(lbl);
        wrap.appendChild(inp);
        return wrap;
    }

    // ---------------------------------------------------------------
    // per-row actions: save, delete, set-default
    // ---------------------------------------------------------------

    function rowStatus(picid, msg, kind) {
        var s = $id('editpics2-rowstatus-' + picid);
        if (!s) return;
        s.textContent = msg || '';
        s.className = 'editpics2-rowstatus' + (kind ? ' editpics2-rowstatus-' + kind : '');
    }

    function readRowFields(row) {
        var kw  = row.querySelector('input[data-kind=keywords]');
        var com = row.querySelector('input[data-kind=comment]');
        return {
            keywords: kw  ? kw.value  : '',
            comment:  com ? com.value : '',
        };
    }

    function saveRow(picid, row) {
        var fields = readRowFields(row);
        rowStatus(picid, 'Saving…', 'pending');
        rpcPOST('/__rpc_userpic_save', {
            picid:        picid,
            keywords:     fields.keywords,
            comment:      fields.comment,
            authas:       cfg.authas,
            lj_form_auth: cfg.formAuth,
        }).then(function (resp) {
            if (!resp || !resp.ok) {
                rowStatus(picid, 'Error: ' + (resp && resp.error ? resp.error : 'unknown'), 'error');
                return;
            }
            // Re-render the row with the canonical server response
            // (in case keyword normalisation changed anything).
            var newRow = buildRow(resp.pic);
            row.parentNode.replaceChild(newRow, row);
            // Update local state too so a subsequent renderGrid()
            // (e.g. after a search change) doesn't lose the edit.
            for (var i = 0; i < STATE.pics.length; i++) {
                if (STATE.pics[i].id === resp.pic.id) STATE.pics[i] = resp.pic;
            }
            var msg = 'Saved.';
            if (resp.warnings && resp.warnings.length) msg += ' ' + resp.warnings.join(' ');
            rowStatus(resp.pic.id, msg, 'ok');
            setTimeout(function () { rowStatus(resp.pic.id, ''); }, 4000);
        }).catch(function (err) {
            rowStatus(picid, 'Network error: ' + err, 'error');
        });
    }

    function deleteRow(picid, row) {
        if (!confirm('Delete this picture? This can\'t be undone.')) return;
        rowStatus(picid, 'Deleting…', 'pending');
        rpcPOST('/__rpc_userpic_delete', {
            picid:        picid,
            authas:       cfg.authas,
            lj_form_auth: cfg.formAuth,
        }).then(function (resp) {
            if (!resp || !resp.ok) {
                rowStatus(picid, 'Error: ' + (resp && resp.error ? resp.error : 'unknown'), 'error');
                return;
            }
            // Remove from local state and the DOM. If the page is now
            // empty (e.g. last pic on page 5), step back a page.
            var was_default = (STATE.defaultPicid === picid);
            STATE.pics = STATE.pics.filter(function (p) { return p.id !== picid; });
            STATE.total -= 1;
            STATE.totalRaw -= 1;
            row.parentNode.removeChild(row);
            if (was_default) {
                // Server clears defaultpicid when the deleted pic was
                // the user's default. Mirror that locally so the
                // header refresh below picks "no default" rather than
                // pointing at a now-404 URL.
                STATE.defaultPicid = 0;
            }
            if (!STATE.pics.length && STATE.page > 1) {
                STATE.page -= 1;
                fetchList();
            } else {
                renderPagination();
                updateDropzoneHint();
                updateHeaderUserpic();
            }
        }).catch(function (err) {
            rowStatus(picid, 'Network error: ' + err, 'error');
        });
    }

    function setDefault(picid) {
        rpcPOST('/__rpc_userpic_default', {
            picid:        picid,
            authas:       cfg.authas,
            lj_form_auth: cfg.formAuth,
        }).then(function (resp) {
            if (!resp || !resp.ok) {
                rowStatus(picid, 'Couldn\'t set default: ' + (resp && resp.error || 'unknown'), 'error');
                return;
            }
            // Refetch so the new default sorts to the top of the
            // list (the server-side sort puts the default first).
            // A pure in-place class swap would leave the new
            // default sitting wherever it was, with no visible
            // movement, which makes the click feel like a no-op.
            STATE.page = 1;
            fetchList();
        }).catch(function (err) {
            rowStatus(picid, 'Network error: ' + err, 'error');
        });
    }

    // ---------------------------------------------------------------
    // pagination + toolbar
    // ---------------------------------------------------------------

    function renderPagination() {
        var bar  = $id('editpics2-pagination');
        var info = $id('editpics2-pageinfo');
        var prev = $id('editpics2-prev');
        var next = $id('editpics2-next');

        if (STATE.totalRaw === 0) {
            bar.hidden = true;
            return;
        }
        bar.hidden = false;

        var ps = STATE.pageSize === 'all' ? STATE.total : STATE.pageSize;
        var start = (STATE.page - 1) * ps + 1;
        var end   = Math.min(start + ps - 1, STATE.total);
        if (STATE.total === 0) start = 0;

        var t = 'Showing ' + start + '–' + end + ' of ' + STATE.total;
        if (STATE.totalPages > 1) t += ' · Page ' + STATE.page + ' of ' + STATE.totalPages;
        info.textContent = t;

        prev.disabled = STATE.page <= 1;
        next.disabled = STATE.page >= STATE.totalPages;
    }

    function bindToolbar() {
        var q = $id('editpics2-q');
        var ps = $id('editpics2-pagesize');
        var prev = $id('editpics2-prev');
        var next = $id('editpics2-next');

        STATE.pageSize = readPageSizePref();
        ps.value = String(STATE.pageSize);

        // Debounced search — every keystroke would hammer the
        // endpoint. 250 ms feels live enough.
        var qTimer = null;
        q.addEventListener('input', function () {
            clearTimeout(qTimer);
            qTimer = setTimeout(function () {
                STATE.q = q.value;
                STATE.page = 1;
                fetchList();
            }, 250);
        });

        ps.addEventListener('change', function () {
            STATE.pageSize = ps.value === 'all' ? 'all' : (parseInt(ps.value, 10) || 25);
            writePageSizePref(STATE.pageSize);
            STATE.page = 1;
            fetchList();
        });

        prev.addEventListener('click', function () {
            if (STATE.page > 1) { STATE.page -= 1; fetchList(); }
        });
        next.addEventListener('click', function () {
            if (STATE.page < STATE.totalPages) { STATE.page += 1; fetchList(); }
        });
    }

    // ---------------------------------------------------------------
    // upload — drag/drop + file picker
    // ---------------------------------------------------------------

    function bindUpload() {
        var dz   = $id('editpics2-dropzone');
        var btn  = $id('editpics2-pickbtn');
        var inp  = $id('editpics2-fileinput');

        if (cfg.uploadsDisabled) {
            dz.classList.add('is-disabled');
            btn.disabled = true;
            inp.disabled = true;
            return;
        }

        btn.addEventListener('click', function () { inp.click(); });
        inp.addEventListener('change', function () {
            if (inp.files && inp.files.length) handleFiles(inp.files);
            inp.value = ''; // reset so picking the same file twice fires change
        });

        ['dragenter','dragover'].forEach(function (e) {
            dz.addEventListener(e, function (ev) {
                ev.preventDefault();
                dz.classList.add('is-dragover');
            });
        });
        ['dragleave','drop'].forEach(function (e) {
            dz.addEventListener(e, function (ev) {
                ev.preventDefault();
                dz.classList.remove('is-dragover');
            });
        });
        dz.addEventListener('drop', function (ev) {
            if (ev.dataTransfer && ev.dataTransfer.files && ev.dataTransfer.files.length) {
                handleFiles(ev.dataTransfer.files);
            }
        });
    }

    function handleFiles(fileList) {
        // Sequential rather than parallel — userpic creation contends
        // on the user row's defaultpicid + the per-user counter, and
        // doing them one at a time gives nice progressive feedback in
        // the upload list.
        var files = Array.prototype.slice.call(fileList);
        files.forEach(queueUpload);
        runUploadQueue();
    }

    var UPLOAD_QUEUE = [];
    var UPLOAD_RUNNING = false;

    // Keyword field for a pending upload row.
    //
    // The classic editor collected keywords as part of the upload form
    // (editpics_old.bml). The dropzone that replaced it in d2d655f did
    // not, and LJ::Userpic->create assigns no default, so every icon
    // uploaded through the new editor arrived with no keyword at all —
    // which also makes it unselectable when posting, since the post
    // form picks userpics by keyword.
    //
    // Keywords have to be collected per file, not once per batch:
    // userpicmap2 is PRIMARY KEY (userid, kwid) and set_keywords does
    // REPLACE INTO, so reusing one keyword across several uploads would
    // make each one silently steal the previous pic's mapping.
    function uploadKwInput(value) {
        return el('input', {
            'class':     'editpics2-upload-kw',
            type:        'text',
            'data-kind': 'keywords',
            value:       value || '',
            placeholder: 'keywords (comma-separated)',
        });
    }

    function rowKwValue(li) {
        var input = li.querySelector('input[data-kind=keywords]');
        return input ? input.value.replace(/^\s+|\s+$/g, '') : '';
    }

    // ---------------------------------------------------------------
    // animated-GIF detection
    //
    // The crop editor draws the source through a <canvas>, and a
    // canvas can only ever hold one frame of an animation. Anything
    // routed through it therefore comes back a still, with no way to
    // recover the other frames in the browser. Detect that up front so
    // the user can decide, rather than handing back a silently dead
    // icon.
    // ---------------------------------------------------------------

    // Walk the GIF block structure and count image descriptors, which
    // is the true frame count. Returns -1 if the bytes don't parse as
    // a GIF, so the caller can drop to the looser scan below rather
    // than treat "couldn't follow it" as "one frame".
    function gifFrameCount(bytes) {
        var n = bytes.length;
        if (n < 14) return -1;
        if (bytes[0] !== 0x47 || bytes[1] !== 0x49 || bytes[2] !== 0x46) return -1;

        // Logical screen descriptor occupies bytes 6..12; its packed
        // field says whether a global colour table follows.
        var packed = bytes[10];
        var p = 13;
        if (packed & 0x80) p += 3 * (1 << ((packed & 0x07) + 1));

        // Extension and image data are both stored as a chain of
        // length-prefixed sub-blocks ending in a zero-length one.
        function skipSubBlocks() {
            while (p < n) {
                var len = bytes[p++];
                if (!len) return true;
                p += len;
            }
            return false;
        }

        var frames = 0;
        while (p < n) {
            var b = bytes[p++];
            if (b === 0x3B) break;              // trailer
            if (b === 0x21) {                   // extension block
                p++;                            // label byte
                if (!skipSubBlocks()) return -1;
            } else if (b === 0x2C) {            // image descriptor = one frame
                frames++;
                if (p + 9 > n) return -1;
                var lpacked = bytes[p + 8];
                p += 9;
                if (lpacked & 0x80) p += 3 * (1 << ((lpacked & 0x07) + 1));
                p++;                            // LZW minimum code size
                if (!skipSubBlocks()) return -1;
            } else {
                return -1;                      // not a block we know
            }
        }
        return frames;
    }

    // Fallback for files the block walk can't follow (truncated
    // downloads, trailing junk after the trailer). Two signatures,
    // either of which means more than one frame was intended:
    // a second Graphic Control Extension header, and the NETSCAPE2.0
    // application extension that carries the loop count.
    function gifLooksAnimated(bytes) {
        var gce = 0;
        for (var i = 0; i + 7 < bytes.length; i++) {
            if (bytes[i] !== 0x21) continue;
            // 21 F9 04 <flags> <delay lo> <delay hi> <transparent idx> 00
            if (bytes[i + 1] === 0xF9 && bytes[i + 2] === 0x04 && bytes[i + 7] === 0x00) {
                if (++gce > 1) return true;
                continue;
            }
            // 21 FF 0B "NETSC" ...
            if (bytes[i + 1] === 0xFF && bytes[i + 2] === 0x0B &&
                bytes[i + 3] === 0x4E && bytes[i + 4] === 0x45 && bytes[i + 5] === 0x54 &&
                bytes[i + 6] === 0x53 && bytes[i + 7] === 0x43) {
                return true;
            }
        }
        return false;
    }

    // FileReader rather than Blob.prototype.arrayBuffer(): the latter
    // is missing on the older mobile Safari and Android builds this
    // page still serves. On a read failure report "not animated" and
    // let the cropper try — the file is already decoding as an image,
    // and refusing on no evidence is worse than the flatten we're
    // guarding against.
    function isAnimatedGif(file, cb) {
        if (!/^image\/gif$/i.test(file.type)) { cb(false); return; }
        var reader = new FileReader();
        reader.onload = function () {
            var bytes  = new Uint8Array(reader.result);
            var frames = gifFrameCount(bytes);
            cb(frames < 0 ? gifLooksAnimated(bytes) : frames > 1);
        };
        reader.onerror = function () { cb(false); };
        reader.readAsArrayBuffer(file);
    }

    function queueUpload(file) {
        var li = el('li', { 'class': 'editpics2-upload editpics2-upload-pending' });
        var head = el('div', { 'class': 'editpics2-upload-head' });
        var name = el('span', { 'class': 'editpics2-upload-name', text: file.name });
        var meta = el('span', { 'class': 'editpics2-upload-meta', text: humanSize(file.size) });
        var stat = el('span', { 'class': 'editpics2-upload-status', text: 'queued' });
        head.appendChild(name);
        head.appendChild(meta);
        head.appendChild(stat);
        li.appendChild(head);
        li.appendChild(uploadKwInput(''));
        $id('editpics2-uploads').appendChild(li);

        // Format check first — the cropper needs to draw the image
        // to a canvas, so anything we can't decode is hopeless.
        if (!/^image\/(png|jpeg|gif)$/i.test(file.type)) {
            li.classList.remove('editpics2-upload-pending');
            li.classList.add('editpics2-upload-error');
            stat.textContent = 'Only PNG, JPEG, or GIF.';
            return;
        }

        // Decode the image client-side. If it's already conformant
        // (≤100×100 in both dimensions and within the byte cap)
        // upload it as-is — that path is the only one that preserves an
        // animated GIF, since it never touches a canvas. Otherwise drop
        // into the inline cropper so the user can pick the 100×100
        // region they want and we re-encode below the byte cap.
        var url = URL.createObjectURL(file);
        var img = new Image();
        img.onload = function () {
            var w   = img.naturalWidth;
            var h   = img.naturalHeight;
            var big = (w > 100 || h > 100);
            var fat = (cfg.maxBytes && file.size > cfg.maxBytes);
            if (!big && !fat) {
                URL.revokeObjectURL(url);
                UPLOAD_QUEUE.push({ file: file, li: li, stat: stat });
                runUploadQueue();
                return;
            }
            function startCrop() {
                stat.textContent = big
                    ? (w + '×' + h + ' — needs cropping')
                    : 'over the size limit — re-encoding';
                li.classList.remove('editpics2-upload-warn');
                li.classList.remove('editpics2-upload-pending');
                li.classList.add('editpics2-upload-editing');
                openCropEditor(file, img, li, head, stat, onCropped, onCropCancelled);
            }

            // Animated GIFs only reach the cropper because they're over
            // one of the limits, and the cropper will hand back frame 1
            // alone. Nothing in the browser can shrink the animation, so
            // put the choice in front of the user: take the still, or go
            // resize it somewhere that understands GIF.
            isAnimatedGif(file, function (animated) {
                if (!animated) { startCrop(); return; }

                li.classList.remove('editpics2-upload-pending');
                li.classList.add('editpics2-upload-warn');
                stat.textContent = 'animated GIF';

                var note = el('div', { 'class': 'editpics2-upload-note' });
                note.appendChild(el('div', {
                    text: 'This GIF is animated. Cropping it here keeps only the '
                        + 'first frame — the editor works through a canvas, which '
                        + 'can\'t hold an animation. To keep it moving, resize the '
                        + 'GIF to 100×100'
                        + (cfg.maxBytes ? ' (under ' + humanSize(cfg.maxBytes) + ')' : '')
                        + ' in a GIF-capable editor and upload that instead.',
                }));

                var noteActions = el('div', { 'class': 'editpics2-cropper-actions' });
                var flattenBtn = el('button', {
                    type:    'button',
                    'class': 'editpics2-savebtn',
                    text:    'Crop anyway (drops the animation)',
                });
                var dropBtn = el('button', {
                    type:    'button',
                    'class': 'editpics2-delbtn',
                    text:    'Cancel',
                });
                noteActions.appendChild(flattenBtn);
                noteActions.appendChild(dropBtn);
                note.appendChild(noteActions);
                li.appendChild(note);

                flattenBtn.addEventListener('click', function () {
                    li.removeChild(note);
                    startCrop();
                });
                dropBtn.addEventListener('click', function () {
                    URL.revokeObjectURL(url);
                    if (li.parentNode) li.parentNode.removeChild(li);
                });
            });

            function onCropped(blob) {
                URL.revokeObjectURL(url);
                // Replace the editor card with a normal pending row.
                // Carry over anything already typed — clear() below
                // takes the original keyword input with it.
                var typedKw = rowKwValue(li);
                clear(li);
                var newName = el('span', {
                    'class': 'editpics2-upload-name',
                    text:    file.name.replace(/\.[^.]+$/, '') + ' (cropped)',
                });
                var newMeta = el('span', {
                    'class': 'editpics2-upload-meta',
                    text:    humanSize(blob.size),
                });
                var newStat = el('span', {
                    'class': 'editpics2-upload-status',
                    text:    'queued',
                });
                var newHead = el('div', { 'class': 'editpics2-upload-head' });
                newHead.appendChild(newName);
                newHead.appendChild(newMeta);
                newHead.appendChild(newStat);
                li.appendChild(newHead);
                li.appendChild(uploadKwInput(typedKw));
                li.classList.remove('editpics2-upload-editing');
                li.classList.add('editpics2-upload-pending');

                // Wrap the blob in a File so the upload endpoint can
                // see a sensible filename in the multipart Content-
                // Disposition. Name and type follow whatever the
                // cropper actually encoded — it emits PNG for PNG and
                // GIF sources and only falls back to JPEG when the
                // lossless copy won't fit the byte cap.
                var outPng  = /^image\/png$/i.test(blob.type);
                var outName = file.name.replace(/\.[^.]+$/, '') + (outPng ? '.png' : '.jpg');
                var outFile = new File([blob], outName, {
                    type: outPng ? 'image/png' : 'image/jpeg',
                });
                UPLOAD_QUEUE.push({ file: outFile, li: li, stat: newStat });
                runUploadQueue();
            }

            function onCropCancelled() {
                URL.revokeObjectURL(url);
                if (li.parentNode) li.parentNode.removeChild(li);
            }
        };
        img.onerror = function () {
            URL.revokeObjectURL(url);
            li.classList.remove('editpics2-upload-pending');
            li.classList.add('editpics2-upload-error');
            stat.textContent = "Couldn't decode this file as an image.";
        };
        img.src = url;
    }

    // ---------------------------------------------------------------
    // inline crop+resize editor
    //
    // Shows up when a user picks a file that's too large in pixels
    // or in bytes for direct upload. Renders the image into a
    // size-fitted box, lets the user drag a 1:1 crop rectangle,
    // and emits a 100×100 blob via canvas.toBlob.
    //
    // Uses Pointer Events so touch on phones works without separate
    // touch handlers — the same pointerdown/move/up triplet drives
    // mouse, pen, and finger.
    // ---------------------------------------------------------------

    function openCropEditor(file, img, li, head, headStat, onSave, onCancel) {
        var MIN_CROP = 20;          // px in display space
        var OUT_SIZE = 100;         // output image edge length
        var QUALITY  = 0.92;        // starting JPEG quality

        // Encode back into the source's format family. PNG is
        // lossless and has an alpha channel, so a PNG or GIF source
        // survives the crop with its transparency and flat colour
        // areas intact; JPEG would composite the transparent pixels
        // onto a solid background and dither the flat ones. The
        // server takes GIF, JPEG and PNG alike and records the real
        // format, so there is nothing downstream that wants a JPEG.
        // A 100×100 PNG is ~40KB uncompressed worst case, well under
        // the byte cap, so the JPEG fallback below is a safety net
        // rather than a routine path.
        var wantsLossless = /^image\/(png|gif)$/i.test(file.type);

        // Build editor DOM
        var editor = el('div', { 'class': 'editpics2-cropper' });

        var info = el('div', { 'class': 'editpics2-cropper-info' });
        info.textContent = 'Drag to move; drag a corner to resize. Output will be ' +
                           OUT_SIZE + '×' + OUT_SIZE + ' ' +
                           (wantsLossless ? 'PNG, with any transparency kept.' : 'JPEG.');
        editor.appendChild(info);

        var stage = el('div', { 'class': 'editpics2-cropper-stage' });
        var canvasArea = el('div', { 'class': 'editpics2-cropper-canvas' });
        var imgEl = el('img', {
            'class': 'editpics2-cropper-img',
            src:    img.src,
            alt:    '',
            // Don't let the browser swallow drag for navigation.
            draggable: 'false',
        });
        canvasArea.appendChild(imgEl);

        var overlay = el('div', { 'class': 'editpics2-cropper-overlay' });
        ['tl','tr','bl','br'].forEach(function (corner) {
            overlay.appendChild(el('div', {
                'class': 'editpics2-cropper-handle h-' + corner,
                'data-handle': corner,
            }));
        });
        canvasArea.appendChild(overlay);
        stage.appendChild(canvasArea);

        var side = el('div', { 'class': 'editpics2-cropper-side' });
        side.appendChild(el('div', { 'class': 'editpics2-cropper-side-label', text: 'Preview' }));
        var preview = el('canvas', {
            'class': 'editpics2-cropper-preview',
            width:   OUT_SIZE,
            height:  OUT_SIZE,
        });
        side.appendChild(preview);

        var actions = el('div', { 'class': 'editpics2-cropper-actions' });
        var saveBtn   = el('button', { type: 'button', 'class': 'editpics2-savebtn', text: 'Save crop'  });
        var cancelBtn = el('button', { type: 'button', 'class': 'editpics2-delbtn', text: 'Cancel'     });
        actions.appendChild(saveBtn);
        actions.appendChild(cancelBtn);
        side.appendChild(actions);
        stage.appendChild(side);

        editor.appendChild(stage);
        li.appendChild(editor);

        // Crop state, in display coordinates relative to canvasArea.
        // Initialized after image lays out so we can read offsetWidth.
        var crop = { x: 0, y: 0, s: 0 };
        var dispW = 0, dispH = 0;

        function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)); }

        function paintOverlay() {
            overlay.style.left   = crop.x + 'px';
            overlay.style.top    = crop.y + 'px';
            overlay.style.width  = crop.s + 'px';
            overlay.style.height = crop.s + 'px';
        }

        // Draw the current crop into `canvas` at output size. Pass
        // opaque=true to white-fill first: JPEG carries no alpha, so
        // an unfilled transparent source composites onto black there.
        // PNG output skips the fill, which is the whole point of
        // choosing it.
        function renderCrop(canvas, opaque) {
            var ctx = canvas.getContext('2d');
            ctx.clearRect(0, 0, OUT_SIZE, OUT_SIZE);
            if (opaque) {
                ctx.fillStyle = '#fff';
                ctx.fillRect(0, 0, OUT_SIZE, OUT_SIZE);
            }
            var scale = img.naturalWidth / dispW;
            ctx.drawImage(img,
                crop.x * scale, crop.y * scale,
                crop.s * scale, crop.s * scale,
                0, 0, OUT_SIZE, OUT_SIZE);
        }

        function paintPreview() {
            renderCrop(preview, !wantsLossless);
        }

        function init() {
            dispW = imgEl.offsetWidth;
            dispH = imgEl.offsetHeight;
            if (!dispW || !dispH) {
                // Layout not ready — try again next frame.
                requestAnimationFrame(init);
                return;
            }
            var initSize = Math.min(dispW, dispH);
            crop.s = initSize;
            crop.x = (dispW - initSize) / 2;
            crop.y = (dispH - initSize) / 2;
            paintOverlay();
            paintPreview();
        }

        // Crop manipulation. Pointer events unify mouse/touch/pen.
        var dragMode = null;     // 'move' | 'tl' | 'tr' | 'bl' | 'br'
        var startCrop = null;
        var startPoint = null;

        function corner(handle) { return handle.getAttribute('data-handle'); }

        function onPointerDown(e) {
            if (e.target.classList.contains('editpics2-cropper-handle')) {
                dragMode = corner(e.target);
            } else if (e.target === overlay || overlay.contains(e.target)) {
                dragMode = 'move';
            } else {
                return;
            }
            startCrop  = { x: crop.x, y: crop.y, s: crop.s };
            startPoint = { x: e.clientX, y: e.clientY };
            try { e.target.setPointerCapture(e.pointerId); } catch (_) {}
            e.preventDefault();
            e.stopPropagation();
        }

        function onPointerMove(e) {
            if (!dragMode) return;
            var dx = e.clientX - startPoint.x;
            var dy = e.clientY - startPoint.y;

            if (dragMode === 'move') {
                crop.x = clamp(startCrop.x + dx, 0, dispW - crop.s);
                crop.y = clamp(startCrop.y + dy, 0, dispH - crop.s);
            } else {
                // Resize, locked to a 1:1 aspect ratio. The diagonal
                // distance from the anchor corner picks the new size;
                // we then offset the crop box so the anchor stays put.
                var s, anchorX, anchorY;
                if (dragMode === 'br') {
                    anchorX = startCrop.x;
                    anchorY = startCrop.y;
                    s = Math.max(startCrop.s + dx, startCrop.s + dy);
                } else if (dragMode === 'tl') {
                    anchorX = startCrop.x + startCrop.s;
                    anchorY = startCrop.y + startCrop.s;
                    s = Math.max(startCrop.s - dx, startCrop.s - dy);
                } else if (dragMode === 'tr') {
                    anchorX = startCrop.x;
                    anchorY = startCrop.y + startCrop.s;
                    s = Math.max(startCrop.s + dx, startCrop.s - dy);
                } else { // 'bl'
                    anchorX = startCrop.x + startCrop.s;
                    anchorY = startCrop.y;
                    s = Math.max(startCrop.s - dx, startCrop.s + dy);
                }

                // Clamp size by what's available between the anchor
                // corner and the image edge in the dragged direction.
                var maxRight  = dispW - anchorX;
                var maxLeft   = anchorX;
                var maxDown   = dispH - anchorY;
                var maxUp     = anchorY;
                var maxByEdge;
                switch (dragMode) {
                    case 'br': maxByEdge = Math.min(maxRight, maxDown); break;
                    case 'tl': maxByEdge = Math.min(maxLeft,  maxUp);   break;
                    case 'tr': maxByEdge = Math.min(maxRight, maxUp);   break;
                    case 'bl': maxByEdge = Math.min(maxLeft,  maxDown); break;
                }
                s = clamp(s, MIN_CROP, maxByEdge);

                switch (dragMode) {
                    case 'br': crop.x = anchorX;       crop.y = anchorY;       break;
                    case 'tl': crop.x = anchorX - s;   crop.y = anchorY - s;   break;
                    case 'tr': crop.x = anchorX;       crop.y = anchorY - s;   break;
                    case 'bl': crop.x = anchorX - s;   crop.y = anchorY;       break;
                }
                crop.s = s;
            }
            paintOverlay();
            paintPreview();
            e.preventDefault();
        }

        function onPointerUp(e) {
            if (!dragMode) return;
            try { e.target.releasePointerCapture(e.pointerId); } catch (_) {}
            dragMode = null;
        }

        // Attach to the canvas area so handles + interior both work.
        canvasArea.addEventListener('pointerdown', onPointerDown);
        canvasArea.addEventListener('pointermove', onPointerMove);
        canvasArea.addEventListener('pointerup',   onPointerUp);
        canvasArea.addEventListener('pointercancel', onPointerUp);

        if (imgEl.complete) init();
        else imgEl.addEventListener('load', init);

        cancelBtn.addEventListener('click', function () { onCancel(); });

        saveBtn.addEventListener('click', function () {
            saveBtn.disabled = true;
            cancelBtn.disabled = true;

            var canvas = document.createElement('canvas');
            canvas.width  = OUT_SIZE;
            canvas.height = OUT_SIZE;

            function encodeFailed() {
                headStat.textContent = "Encode failed.";
                saveBtn.disabled = false;
                cancelBtn.disabled = false;
            }

            // Iteratively drop quality if the encoded blob exceeds the
            // per-pic byte cap — better than failing the upload
            // outright. Assumes the canvas is already white-filled.
            function encodeJpeg(quality) {
                canvas.toBlob(function (blob) {
                    if (!blob) { encodeFailed(); return; }
                    if (cfg.maxBytes && blob.size > cfg.maxBytes && quality > 0.4) {
                        encodeJpeg(Math.max(0.4, quality - 0.1));
                        return;
                    }
                    onSave(blob);
                }, 'image/jpeg', quality);
            }

            if (wantsLossless) {
                renderCrop(canvas, false);
                canvas.toBlob(function (blob) {
                    if (!blob) { encodeFailed(); return; }
                    if (cfg.maxBytes && blob.size > cfg.maxBytes) {
                        // Lossless output doesn't fit. Redraw opaque
                        // and take the lossy encoder rather than reject
                        // the upload, but say so on the row — this is
                        // the point where a transparent background
                        // stops being transparent.
                        headStat.textContent = 'too big as PNG (' + humanSize(blob.size) +
                                               ') — saving as JPEG';
                        renderCrop(canvas, true);
                        encodeJpeg(QUALITY);
                        return;
                    }
                    onSave(blob);
                }, 'image/png');
            } else {
                renderCrop(canvas, true);
                encodeJpeg(QUALITY);
            }
        });
    }

    function runUploadQueue() {
        if (UPLOAD_RUNNING) return;
        var item = UPLOAD_QUEUE.shift();
        if (!item) return;

        UPLOAD_RUNNING = true;
        item.li.classList.remove('editpics2-upload-pending');
        item.li.classList.add('editpics2-upload-uploading');
        item.stat.textContent = 'uploading…';

        // Read the keyword at send time rather than at queue time —
        // uploads run one at a time, so the user is usually still
        // typing into later rows while an earlier one is in flight.
        var sentKw = rowKwValue(item.li);
        rpcUpload('/__rpc_userpic_upload', item.file,
                  sentKw ? { keywords: sentKw } : null)
            .then(function (resp) {
                UPLOAD_RUNNING = false;
                // Cloudflare / origin rate-limit: pause the queue,
                // requeue the current item at the head, resume after
                // a backoff. Tracked attempts so a persistently
                // throttled file eventually gives up.
                if (resp && resp.rateLimited) {
                    item.attempts = (item.attempts || 0) + 1;
                    if (item.attempts <= 5) {
                        var waitMs = Math.min(60000, 5000 * item.attempts);
                        item.li.classList.remove('editpics2-upload-uploading');
                        item.li.classList.add('editpics2-upload-pending');
                        item.stat.textContent = 'rate limited — retrying in ' +
                            Math.round(waitMs / 1000) + 's';
                        UPLOAD_QUEUE.unshift(item);
                        setTimeout(runUploadQueue, waitMs);
                        return;
                    }
                    item.li.classList.remove('editpics2-upload-uploading');
                    item.li.classList.add('editpics2-upload-error');
                    item.stat.textContent = 'gave up after repeated rate-limit responses';
                    runUploadQueue();
                    return;
                }
                if (!resp || !resp.ok) {
                    item.li.classList.remove('editpics2-upload-uploading');
                    item.li.classList.add('editpics2-upload-error');
                    item.stat.textContent = resp && resp.error ? resp.error : 'upload failed';
                } else {
                    item.li.classList.remove('editpics2-upload-uploading');
                    item.li.classList.add('editpics2-upload-ok');
                    addPicLive(resp.pic);
                    if (sentKw) {
                        item.stat.textContent = 'uploaded';
                        // Keyword went up with the file; nothing left
                        // for this row to collect.
                        var applied = item.li.querySelector('input[data-kind=keywords]');
                        if (applied && applied.parentNode)
                            applied.parentNode.removeChild(applied);
                        // Drop the row from the upload list shortly so
                        // the dropzone doesn't grow indefinitely; the
                        // new pic is now in the grid below.
                        setTimeout(function () {
                            if (item.li.parentNode) item.li.parentNode.removeChild(item.li);
                        }, 3500);
                    } else {
                        // The queue starts as soon as files are dropped,
                        // so the first upload normally finishes before
                        // the user has typed anything. Keep the row up
                        // and apply the keyword afterwards instead of
                        // silently leaving an icon that can't be picked.
                        awaitKeyword(item, resp.pic);
                    }
                }
                runUploadQueue();
            })
            .catch(function (err) {
                UPLOAD_RUNNING = false;
                item.li.classList.remove('editpics2-upload-uploading');
                item.li.classList.add('editpics2-upload-error');
                item.stat.textContent = 'network error: ' + err;
                runUploadQueue();
            });
    }

    // Apply a keyword to an already-uploaded pic, for the case where
    // the upload outran the typing. Without a keyword the icon can't be
    // selected on the post form, so a blank row that quietly disappears
    // is exactly the failure this fix exists to prevent — the row stays
    // until the keyword lands.
    function awaitKeyword(item, pic) {
        var input = item.li.querySelector('input[data-kind=keywords]');
        if (!input) return;
        item.stat.textContent = 'uploaded — add a keyword to use it';
        item.li.classList.add('editpics2-upload-needs-kw');

        var saving = false;
        function apply() {
            if (saving) return;
            var kw = rowKwValue(item.li);
            if (!kw) return;
            var card    = document.querySelector(
                '.editpics2-card[data-picid="' + pic.id + '"]');
            var cardCom = card && card.querySelector('input[data-kind=comment]');
            saving = true;
            input.disabled = true;
            item.stat.textContent = 'saving keyword…';
            rpcPOST('/__rpc_userpic_save', {
                picid:        pic.id,
                keywords:     kw,
                // Send the card's current description rather than an
                // empty string — userpic_save treats a missing/blank
                // field as "set it to blank", not "leave it alone".
                comment:      cardCom ? cardCom.value : '',
                authas:       cfg.authas,
                lj_form_auth: cfg.formAuth,
            }).then(function (resp) {
                if (!resp || !resp.ok) {
                    saving = false;
                    input.disabled = false;
                    item.stat.textContent =
                        (resp && resp.error) || 'could not save keyword';
                    return;
                }
                item.stat.textContent = 'uploaded';
                item.li.classList.remove('editpics2-upload-needs-kw');
                var cardKw = card && card.querySelector('input[data-kind=keywords]');
                if (cardKw) cardKw.value = kw;
                setTimeout(function () {
                    if (item.li.parentNode) item.li.parentNode.removeChild(item.li);
                }, 2000);
            }).catch(function (err) {
                saving = false;
                input.disabled = false;
                item.stat.textContent = 'network error: ' + err;
            });
        }

        input.addEventListener('keydown', function (e) {
            if (e.key === 'Enter') { e.preventDefault(); apply(); }
        });
        input.addEventListener('blur', apply);
        try { input.focus(); } catch (e) { /* focus is best-effort */ }
    }

    function addPicLive(pic) {
        // New pics drop in at the front of the local list and the
        // grid. If the user is filtering, the new pic might or might
        // not match — refetch in that case so search results stay
        // consistent.
        STATE.totalRaw += 1;
        if (STATE.q) {
            fetchList();
            return;
        }
        STATE.pics.unshift(pic);
        STATE.total += 1;
        var grid = $id('editpics2-grid');
        // Empty-state placeholder gets replaced by the first row.
        var placeholder = grid.querySelector('.editpics2-empty');
        if (placeholder) clear(grid);
        var row = buildRow(pic);
        grid.insertBefore(row, grid.firstChild);
        // Page might have grown past the page size; re-render
        // pagination + drop the overflow row from the visible page.
        if (STATE.pageSize !== 'all' && STATE.pics.length > STATE.pageSize) {
            STATE.pics.pop();
            if (grid.lastChild) grid.removeChild(grid.lastChild);
            STATE.totalPages = Math.max(1, Math.ceil(STATE.total / STATE.pageSize));
        }
        renderPagination();
        updateDropzoneHint();
    }

    function humanSize(bytes) {
        if (!bytes) return '0 B';
        var u = ['B','KB','MB','GB'];
        var i = Math.min(u.length - 1, Math.floor(Math.log(bytes) / Math.log(1024)));
        return (bytes / Math.pow(1024, i)).toFixed(i ? 1 : 0) + ' ' + u[i];
    }

    // Refresh the page-chrome userpic image (#IJ-sitepage-userpic in
    // the site header, plus any other site-wide displays of the
    // current default pic). Server-side that block is rendered once
    // at page load and points at the user's default-userpic URL —
    // after an AJAX delete or default-change the DOM still references
    // the old picid, which 404s if the pic is gone. Walk the known
    // host elements and either repoint to the new default's URL or
    // hide the block entirely if there's nothing to show.
    function updateHeaderUserpic() {
        // Find the user's currently-default pic in the local state.
        var defPic = null;
        if (STATE.defaultPicid) {
            for (var i = 0; i < STATE.pics.length; i++) {
                if (STATE.pics[i].id === STATE.defaultPicid) {
                    defPic = STATE.pics[i];
                    break;
                }
            }
        }

        // Header userpic block (rendered by every scheme's .look
        // template, around #IJ-sitepage-userpic).
        var hostBlock = document.getElementById('IJ-sitepage-userpic');
        if (hostBlock) {
            var headerImg = hostBlock.querySelector('img');
            if (defPic) {
                if (headerImg) headerImg.src = defPic.url;
                hostBlock.style.display = '';
            } else {
                // No default left (either no pics or none flagged).
                // Hide the block rather than leave a broken image
                // pointing at the now-deleted pic.
                hostBlock.style.display = 'none';
            }
        }

        // entry-form userpic preview if for some reason it's also on
        // the page (it isn't on /editpics.bml today, but harmless to
        // keep in sync if someone embeds the editor inline later).
        var preview = document.getElementById('userpic_preview_image');
        if (preview && defPic) preview.src = defPic.url;
    }

    function updateDropzoneHint() {
        var h = $id('editpics2-dz-hint');
        if (!h) return;
        var bits = [];
        if (cfg.maxUserpics) {
            bits.push(STATE.totalRaw + ' / ' + cfg.maxUserpics + ' used');
        } else {
            bits.push(STATE.totalRaw + ' uploaded');
        }
        bits.push('PNG, JPEG, GIF — up to ' + humanSize(cfg.maxBytes));
        h.textContent = bits.join(' · ');
    }

    // ---------------------------------------------------------------
    // boot
    // ---------------------------------------------------------------

    function init() {
        cfg = window.EditPics2Config || {};
        if (!cfg.formAuth) {
            // Page wasn't bootstrapped — likely a logged-out request
            // that got past noscript somehow. Bail; the static
            // fallback links to the classic editor.
            return;
        }
        bindToolbar();
        bindUpload();
        bindBulkBar();
        fetchList();
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', init);
    } else {
        init();
    }
})();
