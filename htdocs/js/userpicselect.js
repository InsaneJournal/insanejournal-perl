UserpicSelect = new Class (LJ_IPPU, {
  init: function () {
    UserpicSelect.superClass.init.apply(this, ["Choose Userpic"]);

    // Direct class on the modal so CSS scoping doesn't rely on
    // `:has()`. Older Firefox (e.g. 115 ESR) doesn't support
    // `:has()` and was rendering the modal without flex/scroll
    // because `div.lj_ippu:has(div.ups_search)` never matched.
    this.addClass("ups_modal");

    // Default size; the user can resize from the bottom-right
    // corner (CSS `resize: both` on .lj_ippu) and the userpic grid
    // re-flows its column count to match. min-width/min-height
    // constraints live in ups.css.
    this.setDimensions("640px", "560px");

    this.selectedPicid = null;
    this.displayPics = null;
    this.dataLoaded = false;

    // Pagination — page size is persisted across opens via
    // localStorage so the user only has to set it once. "all" is
    // the magic value for "no paging, show everything".
    this.pageSize    = UserpicSelect.readPageSizePref();
    this.currentPage = 1;

    // Thumbnail size — 1 = large (100px), 2 = medium (50px),
    // 3 = small (33px). Persisted alongside the page-size pref.
    this.imgScale = UserpicSelect.readImgScalePref();

    this.picSelectedCallback = null;

    var template = new Template( UserpicSelect.top );
    var templates = { body: template };
    this.setContent(template.exec(
        new Template.Context(
            { pageSize: this.pageSize, imgScale: this.imgScale },
            templates
        )
    ));
    this.setHiddenCallback(this.hidden.bind(this));

    this.pageSizeHandlerBound = false;
  },

  // Wire the toolbar dropdowns (page size, thumbnail size). Called
  // from show() because at init time the IPPU content isn't yet in
  // the document — $("ups_pagesize") returns null and the listener
  // silently never attaches. Guarded so repeated show() calls don't
  // stack handlers.
  bindToolbarHandlers: function () {
    if (this.toolbarHandlersBound) return;
    var self = this;

    var psMenu = $("ups_pagesize");
    if (psMenu) {
        DOM.addEventListener(psMenu, "change", function () {
            self.pageSize = psMenu.value === "all"
                ? "all"
                : (parseInt(psMenu.value, 10) || 25);
            UserpicSelect.writePageSizePref(self.pageSize);
            self.currentPage = 1;
            self.redraw();
        });
        // Reflect the current preference if it doesn't match what was
        // baked into the template (e.g. localStorage updated mid-session).
        psMenu.value = String(this.pageSize);
    }

    var sizeMenu = $("ups_imgscale");
    if (sizeMenu) {
        DOM.addEventListener(sizeMenu, "change", function () {
            var v = parseInt(sizeMenu.value, 10);
            self.imgScale = (v === 2 || v === 3) ? v : 1;
            UserpicSelect.writeImgScalePref(self.imgScale);
            self.redraw();
        });
        sizeMenu.value = String(this.imgScale);
    }

    this.toolbarHandlersBound = true;
  },

  // Slice a {pics, ids} bag down to the current page. Returns the
  // sub-bag plus the metadata the pagination bar needs.
  paginate: function (pics) {
    var ids   = (pics && pics.ids) || [];
    var total = ids.length;
    var size  = this.pageSize;
    var totalPages = (size === "all" || size === 0)
        ? 1
        : Math.max(1, Math.ceil(total / size));

    if (this.currentPage > totalPages) this.currentPage = totalPages;
    if (this.currentPage < 1) this.currentPage = 1;

    var start, end;
    if (size === "all" || size === 0) {
        start = 0;
        end = total;
    } else {
        start = (this.currentPage - 1) * size;
        end = Math.min(start + size, total);
    }

    var pageIds = ids.slice(start, end);
    var pagePics = { pics: {}, ids: pageIds };
    for (var i = 0; i < pageIds.length; i++) {
        var picid = pageIds[i];
        pagePics.pics[picid] = pics.pics[picid];
    }

    return {
        pics: pagePics,
        totalPages: totalPages,
        currentPage: this.currentPage,
        total: total,
        start: start,
        end: end
    };
  },

  show: function() {
    UserpicSelect.superClass.show.apply(this, []);

    // Modal content is only in the document after the IPPU is shown,
    // so wire DOM handlers that target the static top template here.
    this.bindToolbarHandlers();

    if (!this.dataLoaded) {
      this.setStatus("Loading...");
      this.loadPics();
      this.dataLoaded = true;
    } else {
      this.redraw();
    }
  },

  // hide the hourglass when window is closed
  hidden: function () {
    if (this.hourglass)
      this.hourglass.hide();
  },

  // set a callback to be called when the "select" button is clicked
  setPicSelectedCallback: function (callback) {
    this.picSelectedCallback = callback;
  },

  // called when the "select" button is clicked
  closeButtonClicked: function (evt) {
      if (this.picSelectedCallback) {
          var selectedKws = [];
          if (this.selectedPicid) {
              var kws = this.pics.pics[this.selectedPicid+""].keywords;
              if (kws && kws.length) selectedKws = kws;
          }

          this.picSelectedCallback(this.selectedPicid, selectedKws);
      }

    this.hide();
  },

  setStatus: function(status) {
      this.setField({'status': status});
  },

  setField: function(vars) {
    var template = new Template( UserpicSelect.dynamic );
    var userpics_template = new Template( UserpicSelect.userpics );
    var pagination_template = new Template( UserpicSelect.pagination );

    var templates = {
      body: template,
      userpics: userpics_template,
      pagination: pagination_template
    };

    if (!vars.pics)
      vars.pics = this.pics || {};

    if (!vars.status)
      vars.status = "";

    vars.imgScale = this.imgScale;

    // Slice down to the current page. The grid renders only the
    // page's pics; the pagination bar shows totals and prev/next.
    var pageInfo  = this.paginate(vars.pics);
    vars.pics     = pageInfo.pics;
    vars.page     = pageInfo;

    $("ups_dynamic").innerHTML = (template.exec( new Template.Context( vars, templates ) ));

    if (!vars.pics.ids)
      return;

    // we redrew the window so reselect the current selection, if any
    if (this.selectedPicid)
      this.selectPic(this.selectedPicid);

    var self = this;

    // Single click delegation handler on the grid container.
    // Replaces the old SelectableTable instance, which forced a
    // <table>/<td> structure and only supported toggle semantics
    // we didn't actually want. This grid uses a div layout so a
    // CSS `auto-fill` track can pick the column count based on
    // available width.
    var grid = $("ups_userpics_grid");
    if (grid) {
        DOM.addEventListener(grid, "click", function (evt) {
            evt = Event.prep(evt);
            var cell = DOM.getFirstAncestorByClassName(evt.target, "ups_cell", true);
            if (!cell) return;
            var picid = cell.getAttribute("data-picid");
            if (!picid) return;
            self.selectPic(picid);
        });
        // Double-click = pick + close, the same as Select-then-Enter.
        // Saves a click for the common "I see the one I want" case.
        DOM.addEventListener(grid, "dblclick", function (evt) {
            evt = Event.prep(evt);
            var cell = DOM.getFirstAncestorByClassName(evt.target, "ups_cell", true);
            if (!cell) return;
            var picid = cell.getAttribute("data-picid");
            if (!picid) return;
            self.selectPic(picid);
            self.closeButtonClicked(evt);
        });
    }

    // Pagination buttons live inside the dynamic template, so they
    // get rewritten on every redraw — rebind here. We must stop the
    // click event from bubbling: redrawing replaces the button node
    // in-flight, and the IPPU framework's outside-click watcher then
    // sees a detached `target` (no `.ippu` ancestors) and closes the
    // whole modal as if the user clicked outside.
    var prevBtn = $("ups_prev_page");
    var nextBtn = $("ups_next_page");
    if (prevBtn) {
        DOM.addEventListener(prevBtn, "click", function (evt) {
            Event.stop(evt);
            if (self.currentPage > 1) {
                self.currentPage--;
                self.setField({ pics: self.displayPics });
            }
        });
        if (pageInfo.currentPage <= 1) prevBtn.disabled = true;
    }
    if (nextBtn) {
        DOM.addEventListener(nextBtn, "click", function (evt) {
            Event.stop(evt);
            if (self.currentPage < pageInfo.totalPages) {
                self.currentPage++;
                self.setField({ pics: self.displayPics });
            }
        });
        if (pageInfo.currentPage >= pageInfo.totalPages) nextBtn.disabled = true;
    }

    DOM.addEventListener($("ups_closebutton"), "click", this.closeButtonClicked.bindEventListener(this));
  },

  kwmenuChange: function(evt) {
    this.selectPic($("ups_kwmenu").value);
  },

  selectPic: function(picid) {
    if (this.selectedPicid) {
        DOM.removeClassName($("ups_upicimg" + this.selectedPicid), "ups_selected");
        DOM.removeClassName($("ups_cell" + this.selectedPicid), "ups_selected_cell");
    }

    this.selectedPicid = picid;

    if (picid) {
        // find the current pic and cell
        var picimg =  $("ups_upicimg" + picid);
        var cell   =  $("ups_cell" + picid);

        if (!picimg || !cell)
            return;

        // hilight the userpic
        DOM.addClassName(picimg, "ups_selected");

        // hilight the cell
        DOM.addClassName(cell, "ups_selected_cell");

        // enable the select button
        $("ups_closebutton").disabled = false;

        // select the current selectedPicid in the dropdown
        this.setDropdown();
    } else {
        $("ups_closebutton").disabled = true;
    }
  },

  // filter by keyword/comment
  filterPics: function(evt) {
    var searchbox = $("ups_search");

    if (!searchbox)
      return;

    var filter = searchbox.value.toLocaleUpperCase();
    var pics = this.pics;

    // Filter changes invalidate the current page index — reset to
    // page 1 so the user always sees results from the top.
    this.currentPage = 1;

    if (!filter) {
      this.setPics(pics);
      return;
    }

    // if there is a filter and there is selected text in the field assume that it's
    // inputcomplete text and ignore the rest of the selection.
    if (searchbox.selectionStart && searchbox.selectionStart > 0)
      filter = searchbox.value.substr(0, searchbox.selectionStart).toLocaleUpperCase();

    var newpics = {
      "pics": [],
      "ids": []
    };

    for (var i=0; i<pics.ids.length; i++) {
      var picid = pics.ids[i];
      var pic = pics.pics[picid];

      if (!pic)
        continue;

      for (var j=0; j < pic.keywords.length; j++) {
        var kw = pic.keywords[j];

        var piccomment = "";
        if (pic.comment)
          piccomment = pic.comment.toLocaleUpperCase();

        if(kw.toLocaleUpperCase().indexOf(filter) != -1 || // matches a keyword
           (piccomment && piccomment.indexOf(filter) != -1) || // matches comment
           (pic.keywords.join(", ").toLocaleUpperCase().indexOf(filter) != -1)) { // matches comma-seperated list of keywords

          newpics.pics[picid] = pic;
          newpics.ids.push(picid);
          break;
        }
      }
    }

    if (this.pics != newpics)
      this.setPics(newpics);

    // if we've filtered down to one pic and we don't currently have a selected pic, select it
    if (newpics.ids.length == 1 && !this.selectedPicid)
      this.selectPic(newpics.ids[0]);
  },

  setDropdown: function(pics) {
    var menu = $("ups_kwmenu");

    for (var i=0; i < menu.length; i++)
      menu.remove(i);

    menu.length = 0;

    if (!pics)
      pics = this.pics;

    if (!pics || !pics.ids)
      return;

    for (var i=0; i < pics.ids.length; i++) {
      var picid = pics.ids[i];
      var pic = pics.pics[picid];

      if (!pic)
        continue;

      var sel = false;
      var self = this;

      pic.keywords.forEach(function (kw) {
          // add to dropdown
          var picopt = document.createElement("option");
          picopt.text = kw;
          picopt.value = picid;

          if (! sel) {
              picopt.selected = self.selectedPicid ? self.selectedPicid == picid : false;
              sel = picopt.selected;
          }

          Try.these(
                    function () { menu.add(picopt, 0); },    // everything else
                    function () { menu.add(picopt, null); }  // IE
                    );
      });
    }
  },

  picsReceived: function(picinfo) {
    if (picinfo && picinfo.alert) { // got an error
      this.handleError(picinfo.alert);
      return;
    }

    if (!picinfo || !picinfo.ids || !picinfo.pics || !picinfo.ids.length)
      return;

    var piccount = picinfo.ids.length;

    // force convert integers to strings
    for (var i=0; i < piccount; i++) {
      var picid = picinfo.ids[i];

      var pic = picinfo.pics[picid];

      if (!pic)
        continue;

      if (pic.comment)
        pic.comment += "";

      for (var j=0; j < pic.keywords.length; j++)
        pic.keywords[j] += "";
    }

    // Don't auto-pick a scale based on piccount any more — the
    // user's saved preference (via the Size dropdown) is the
    // authoritative source. The pagination already keeps the
    // visible count manageable for big collections.

    this.pics = picinfo;

    this.setPics(picinfo);
    this.redraw();

    if (this.hourglass)
      this.hourglass.hide();
  },

  redraw: function () {
    this.setStatus();

    if (!this.pics)
      return;

    this.setPics(this.pics);

    if (this.hourglass)
      this.hourglass.hide();

    var keywords = [], comments = [];
    for (var i=0; i < this.pics.ids.length; i++) {
      var picid = this.pics.ids[i];
      var pic = this.pics.pics[picid];

      for (var j=0; j < pic.keywords.length; j++)
        keywords.push(pic.keywords[j]);

      comments.push(pic.comment);
    }

    var searchbox = $("ups_search");
    var compdata = new InputCompleteData(keywords.concat(comments));
    var whut = new InputComplete(searchbox, compdata);

    DOM.addEventListener(searchbox, "keydown",  this.filterPics.bind(this));
    DOM.addEventListener(searchbox, "keyup",    this.filterPics.bind(this));
    DOM.addEventListener(searchbox, "focus",    this.filterPics.bind(this));

    try {
      searchbox.focus();
    } catch(e) {}

    DOM.addEventListener($("ups_kwmenu"), "change", this.kwmenuChange.bindEventListener(this));
  },

  setPics: function(pics) {
    if (this.displayPics == pics)
      return;

    this.displayPics = pics;

    this.setField({'pics': pics});
    this.setDropdown(pics);
  },

  handleError: function(err) {
    log("Error: " + err);
    this.hourglass.hide();
  },

  loadPics: function() {
    this.hourglass = new Hourglass($("ups_userpics"));
    var reqOpts = {};
    reqOpts.url = Site.currentJournal ? "/" + Site.currentJournal + "/__rpc_userpicselect" : "/__rpc_userpicselect";
    reqOpts.url += "?auth_token=" + encodeURIComponent(LiveJournal.rpcAuthToken("userpicselect"));
    reqOpts.onData = this.picsReceived.bind(this);
    reqOpts.onError = this.handleError.bind(this);
    HTTPReq.getJSON(reqOpts);
  }
});

// Pagination preference helpers — kept on the constructor so they're
// callable before any instance exists.
UserpicSelect.PAGE_SIZE_KEY = "ij_ups_page_size";
UserpicSelect.DEFAULT_PAGE_SIZE = 25;
UserpicSelect.PAGE_SIZE_OPTIONS = [10, 25, 50, 100, 250, "all"];

UserpicSelect.readPageSizePref = function () {
    var raw;
    try { raw = window.localStorage.getItem(UserpicSelect.PAGE_SIZE_KEY); }
    catch (e) { raw = null; }
    if (raw === "all") return "all";
    var n = parseInt(raw, 10);
    if (n && UserpicSelect.PAGE_SIZE_OPTIONS.indexOf(n) !== -1) return n;
    return UserpicSelect.DEFAULT_PAGE_SIZE;
};

UserpicSelect.writePageSizePref = function (size) {
    try { window.localStorage.setItem(UserpicSelect.PAGE_SIZE_KEY, String(size)); }
    catch (e) {}
};

// Thumbnail-size preference. 1 = large (~100px), 2 = medium (~50px),
// 3 = small (~33px). Same persistence pattern as the page-size pref.
UserpicSelect.IMG_SCALE_KEY = "ij_ups_img_scale";
UserpicSelect.DEFAULT_IMG_SCALE = 1;

UserpicSelect.readImgScalePref = function () {
    var raw;
    try { raw = window.localStorage.getItem(UserpicSelect.IMG_SCALE_KEY); }
    catch (e) { raw = null; }
    var n = parseInt(raw, 10);
    if (n === 1 || n === 2 || n === 3) return n;
    return UserpicSelect.DEFAULT_IMG_SCALE;
};

UserpicSelect.writeImgScalePref = function (scale) {
    try { window.localStorage.setItem(UserpicSelect.IMG_SCALE_KEY, String(scale)); }
    catch (e) {}
};

// Templates
UserpicSelect.top = "\
      <div class='ups_search'>\
       <span class='ups_searchbox'>\
         Search: <input type='text' id='ups_search'>\
         Select: <select id='ups_kwmenu'><option value=''></option></select>\
         Per page: <select id='ups_pagesize'>\
           <option value='10'  [# if (pageSize == 10)  { #]selected[# } #]>10</option>\
           <option value='25'  [# if (pageSize == 25)  { #]selected[# } #]>25</option>\
           <option value='50'  [# if (pageSize == 50)  { #]selected[# } #]>50</option>\
           <option value='100' [# if (pageSize == 100) { #]selected[# } #]>100</option>\
           <option value='250' [# if (pageSize == 250) { #]selected[# } #]>250</option>\
           <option value='all' [# if (pageSize == 'all') { #]selected[# } #]>All</option>\
         </select>\
         Size: <select id='ups_imgscale'>\
           <option value='1' [# if (imgScale == 1) { #]selected[# } #]>Large</option>\
           <option value='2' [# if (imgScale == 2) { #]selected[# } #]>Medium</option>\
           <option value='3' [# if (imgScale == 3) { #]selected[# } #]>Small</option>\
         </select>\
         </span>\
      </div>\
      <div id='ups_dynamic'></div>";

UserpicSelect.dynamic = "\
       [# if (status) { #] <div class='ups_status'>[#| status #]</div> [# } #]\
         <div class='ups_userpics' id='ups_userpics'>\
           [#= context.include( 'userpics' ) #]\
           &nbsp;\
         </div>\
         [#= context.include( 'pagination' ) #]\
      <div class='ups_closebuttonarea'>\
       <input type='button' id='ups_closebutton' value='Select' disabled='true' />\
      </div>";

// Pagination bar. We always render it (even when there's a single
// page) so the user has the totals reference, but the prev/next
// buttons are disabled at the page boundaries.
UserpicSelect.pagination = "\
[# if (page && page.total > 0) { #]\
  <div class='ups_pagination'>\
    <input type='button' id='ups_prev_page' value='&larr; Prev' />\
    <span class='ups_pageinfo'>\
      Showing [#= page.start + 1 #]&ndash;[#= page.end #] of [#= page.total #]\
      [# if (page.totalPages > 1) { #]\
        &middot; Page [#= page.currentPage #] of [#= page.totalPages #]\
      [# } #]\
    </span>\
    <input type='button' id='ups_next_page' value='Next &rarr;' />\
  </div>\
[# } #]";

// Grid layout. The container's `grid-template-columns` is
// `repeat(auto-fill, minmax(--ups-cell-w, 1fr))` in ups.css, which
// is why we no longer need rows or even/odd row classes — the
// browser packs cells into however many columns fit, and re-flows
// when the modal is resized. `data-picid` replaces the colon-bearing
// `lj_ups:picid` attribute so it parses cleanly as plain HTML.
UserpicSelect.userpics = "\
[# if(pics && pics.ids) { #] \
   <div class='ups_grid' id='ups_userpics_grid' style='--ups-img: [#= 100 / imgScale #]px;'> \
   [# for (var i = 0; i < pics.ids.length; i++) { \
        var picid = pics.ids[i]; \
        var pic   = pics.pics[picid]; \
        if (!pic) continue; \
        var pickws = pic.keywords; #] \
     <div class='ups_cell' data-picid='[#= picid #]' id='ups_cell[#= picid #]'> \
       <div class='ups_thumb'> \
         <img src='[#= pic.url #]' \
              width='[#= finiteInt(pic.width / imgScale) #]' \
              height='[#= finiteInt(pic.height / imgScale) #]' \
              id='ups_upicimg[#= picid #]' \
              class='ups_upic' \
              alt='' /> \
       </div> \
       <div class='ups_meta'> \
         <div class='ups_kws' title='[#| pickws.join(', ') #]'>[#| pickws.join(', ') #]</div> \
         [# if (pic.comment) { #] \
           <div class='ups_comment' title='[#| pic.comment #]'>[#= pic.comment #]</div> \
         [# } #] \
       </div> \
     </div> \
   [# } #] \
   </div> \
[# } #] \
";
