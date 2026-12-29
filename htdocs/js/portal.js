var portalAnimating = {};
var portalFading = {};
var box_reloading = {};
var add_portal_module_menu_html = "";
var boxControlsVisible = null;

// for comment management
var LJ_cmtinfo;
var current_pboxid;

function userhook_delete_comment_ARG (talkid) {
  hideElement('ljcmt'+talkid);
  if(current_pboxid)
    updatePortalBox(current_pboxid);
}

// handle clicks
function portalDoClick(e) {
  var evt = new xEvent(e);

  if (!evt)
    return;

  // hide the menu unless they clicked on it
  var menu = getPortalMenu('addbox');

  var parent = xParent(evt.target, true);
  var targetClasses = evt.target.className;
  if (parent && xDef(parent.className))
    targetClasses += parent.className;

  // don't mess with menu stuff if the menu was clicked
  if (targetClasses && targetClasses.indexOf('PortalMenuItem') != -1)
    return;

  if (menu && menu.isOpen == 1) {
    hidePortalMenu('addbox');
  }
}

// run when page is loaded
function setupPortal() {
  updateAddPortalModuleMenu();

  // if safari or IE Windows, use fading prefs
  // otherwise disable, because other guys can't handle it right
  var safari = xUA.indexOf('safari');
  if (safari == -1 && !(xIE4Up && !xMac)) {
    if (Site.doFade)
      Site.doFade = 0;
  }

  portalRegEvent(document.body, "mousemove", portalMouseMove);
}

function portalGetXTR () {
  var xtr;
  var ex;

  if (typeof(XMLHttpRequest) != "undefined") {
    xtr = new XMLHttpRequest();
  } else {
    try {
      xtr = new ActiveXObject("Msxml2.XMLHTTP.4.0");
    } catch (ex) {
      try {
        xtr = new ActiveXObject("Msxml2.XMLHTTP");
      } catch (ex) {
      }
    }
  }

  // let me explain this.  Opera 8 does XMLHttpRequest, but not setRequestHeader.
  // no problem, we thought:  we'll test for setRequestHeader and if it's not present
  // then fall back to the old behavior (treat it as not working).  BUT --- IE6 won't
  // let you even test for setRequestHeader without throwing an exception (you need
  // to call .open on the .xtr first or something)
  try {
    if (xtr && ! xtr.setRequestHeader)
      xtr = null;
  } catch (ex) { }

  return xtr;
}

function deletePortalBox (pboxid) {
  var delbox = xGetElementById("pbox" + pboxid);

  if (delbox)
    animateClose(delbox);

  return evalXrequest("delbox=1&pboxid=" + pboxid);
}

function addPortalBox (type, col, sortorder) {
  return evalXrequest("addbox=1&boxtype=" + type + "&boxcol=" + col);
}

function resetBox (pboxid) {
  return evalXrequest("resetbox=1&pboxid="+pboxid);
}

// Portal RPC entry point. CSP-strict — server returns `{ops:[...]}`,
// dispatched declaratively via LJ.PortalOps.handlers. The name is
// retained (rather than renamed to e.g. `portalRpc`) because the
// 2005-era box-action callsites scattered through this file already
// call it, and a rename has no behavioural payoff.
function evalXrequest(request, widget) {
  return jsonXrequest(request, widget);
}

// CSP-strict JSON RPC path. Server returns `{ops: [...]}`; each op is
// dispatched against the table in LJ.PortalOps.handlers. No eval, no
// `new Function`, fully compatible with `script-src` without
// `unsafe-eval`.
//
// `opsCallback` is optional and runs after every op has been
// dispatched; it gets the op list so a caller can read a value out of
// the response it asked for (see the getmenu callsites). It gets null
// if the response wasn't parseable.
function jsonXrequest(request, widget, opsCallback) {
  var hourglass = null;
  if (widget) {
    hourglass = new Hourglass(widget);
  }

  var done = function (responseText) {
    if (hourglass) hourglass.hide();
    var payload = null;
    try { payload = JSON.parse(responseText); }
    catch (e) { payload = null; }

    if (!payload) {
      if (opsCallback) opsCallback(null);
      else alert('Portal RPC: unexpected non-JSON response from server.');
      return;
    }

    var ops = payload.ops || [];
    for (var i = 0; i < ops.length; i++) {
      var op = ops[i];
      var handler = LJ.PortalOps.handlers[op.type];
      if (!handler) {
        if (window.console && console.warn) {
          console.warn('Portal RPC: unknown op type', op.type, op);
        }
        continue;
      }
      try { handler(op); }
      catch (e) {
        if (window.console && console.error) {
          console.error('Portal RPC op', op.type, 'failed:', e);
        }
      }
    }

    if (opsCallback) opsCallback(ops);
  };

  return doXrequestJSON(request, done);
}

// Pull the menu HTML back out of a `set_menu_html` op. Returns null if
// the server didn't send one, which the callers report as an error.
function portalMenuHtmlFromOps(ops, menu) {
  if (!ops) return null;
  for (var i = 0; i < ops.length; i++) {
    if (ops[i].type == 'set_menu_html' && ops[i].menu == menu)
      return ops[i].html || '';
  }
  return null;
}

// POSTs to the portal endpoint with Accept: application/json so the
// server answers with the JSON ops protocol. The only transport left —
// every portal RPC goes through here.
function doXrequestJSON(postdata, finishcallback) {
  var state_callback = function () {
    if (xtr && xtr.readyState == 4 && xtr.status == 200) {
      if (finishcallback) finishcallback(xtr.responseText);
    }
  };
  var xtr = portalGetXTR();
  if (!xtr) return true;
  xtr.open("POST", Site.postUrl, true);
  xtr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
  xtr.setRequestHeader("Accept", "application/json");
  postdata = "jsmode=1&" + postdata;
  xtr.onreadystatechange = state_callback;
  xtr.send(postdata);
  return false;
}

// ---------------------------------------------------------------------
// Op dispatcher + per-box init handlers
//
// Each op the server emits is interpreted here. Op types cover a small
// surface of DOM operations; the dispatch table below lets a strict-CSP
// page run them as named operations without `eval()`.
//
// Per-box init handlers — invoked by the `init_box` op — live in
// LJ.PortalBoxHandlers and are registered by name. To add a new box
// type that needs custom post-reload setup, override box_updated_ops
// on the server side and register a matching handler here.
// ---------------------------------------------------------------------
window.LJ = window.LJ || {};
LJ.PortalBoxHandlers = LJ.PortalBoxHandlers || {};

LJ.PortalBoxHandlers.cprod = function (args) {
  if (window.CProd && typeof CProd.attachNextClickListener === 'function') {
    CProd.attachNextClickListener();
  }
};

LJ.PortalBoxHandlers.recent_comments = function (args) {
  if (typeof setupAjax === 'function') {
    setupAjax();
  }
};

LJ.PortalOps = LJ.PortalOps || {};
LJ.PortalOps.handlers = {
  alert: function (op) { alert(op.message || ''); },

  display_box: function (op) {
    var parent = xGetElementById(op.parent);
    if (!parent) return;
    var box = xCreateElement('div');
    box.id = op.id;
    box.className = op.boxClass;
    box.innerHTML = op.innerHTML || '';
    xAppendChild(parent, box);
    fadeIn(box, 200);
  },

  update_box: function (op) {
    var box = xGetElementById('pbox' + op.pboxid);
    if (box) box.innerHTML = op.innerHTML || '';
  },

  update_box_titlebar: function (op) {
    var bar = xGetElementById('pboxtitlebar' + op.pboxid);
    if (bar) bar.innerHTML = op.innerHTML || '';
  },

  update_config_dialog: function (op) {
    var dlg = xGetElementById('PortalFensterContentconfig' + op.pboxid);
    if (dlg) dlg.innerHTML = op.innerHTML || '';
  },

  display_fenster: function (op) {
    var parent = xGetElementById(op.parent);
    if (!parent) return;
    var fenster = xCreateElement('div');
    xAppendChild(document.body, fenster);
    fenster.id = op.id;
    fenster.style.position = 'absolute';
    fenster.className = op.fensterClass;
    var safeTitle = String(op.title || '')
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    fenster.innerHTML =
      '<div class="PortalPatternedTitleBar" id="portalbar' + op.id + '">' +
        '<span class="PortalTitleBarText">' + safeTitle + '</span>' +
      '</div>' +
      '<div class="PortalFensterContent NormalCursor" id="PortalFensterContent' +
        op.id + '">' + (op.innerHTML || '') + '</div>';
    fadeIn(fenster);
    fenster.style.zIndex = 4;
  },

  position_near: function (op) {
    var target = xGetElementById(op.id);
    var anchor = xGetElementById(op.anchor);
    if (target && anchor) {
      xTop(target, xPageY(anchor));
      centerBoxX(target);
    }
  },

  swap_boxes: function (op) {
    var a = xGetElementById(op.aId);
    var b = xGetElementById(op.bId);
    if (!a || !b) return;
    var aNext = a.nextSibling;
    var bParent = b.parentNode;
    bParent.insertBefore(a, b);
    if (aNext && aNext.parentNode) {
      aNext.parentNode.insertBefore(b, aNext);
    } else if (a.parentNode) {
      a.parentNode.appendChild(b);
    }
  },

  move_before: function (op) {
    var moved = xGetElementById('pbox' + op.pboxid);
    var before = xGetElementById(op.beforeId);
    if (moved && before && before.parentNode) {
      before.parentNode.insertBefore(moved, before);
    }
  },

  box_reloading_clear: function (op) {
    if (window.box_reloading && box_reloading[op.pboxid]) {
      box_reloading[op.pboxid] = 0;
    }
  },

  hide_config_box: function (op) {
    if (typeof hideConfigPortalBox === 'function') {
      hideConfigPortalBox(op.pboxid);
    }
  },

  update_add_menu: function (op) {
    if (typeof updateAddPortalModuleMenu === 'function') {
      updateAddPortalModuleMenu();
    }
  },

  set_menu_html: function (op) {
    // `getmenu` returns the menu HTML; the caller will already have a
    // pending menu-html buffer (add_portal_module_menu_html) to update.
    // The caller is responsible for wiring this op to its callback.
    if (op.menu === 'addbox') {
      add_portal_module_menu_html = op.html || '';
    }
  },

  set_status_text: function (op) {
    // Text, not HTML — this is the "Saved."-style feedback a box shows
    // after handling its own request.
    var el = xGetElementById(op.id);
    if (!el) return;
    el.innerHTML = '';
    el.appendChild(document.createTextNode(op.text || ''));
    el.style.display = 'inline';
  },

  set_global: function (op) {
    // Restricted to a known-allowed set so a compromised endpoint
    // can't write arbitrary globals.
    var ALLOWED = { LJ_cmtinfo: 1, current_pboxid: 1 };
    if (ALLOWED[op.key]) {
      window[op.key] = op.value;
    } else if (window.console && console.warn) {
      console.warn('Portal RPC set_global blocked for key', op.key);
    }
  },

  init_box: function (op) {
    var handler = LJ.PortalBoxHandlers[op.handler];
    if (typeof handler === 'function') {
      handler(op.args || {});
    } else if (window.console && console.warn) {
      console.warn('Portal RPC: unknown box init handler', op.handler);
    }
  },

  reload_page: function (op) {
    if (op.url) window.location.href = op.url;
    else window.location.reload();
  }
};

// ask if they want to reset their portal
function askResetAll(confirmtext) {

  // clicked cancel? don't do anything
  if (!confirm(confirmtext))
    return false;

  // do a post to reset everything
  if (evalXrequest("resetalldo=1&resetyes=Yes")) {
    return true;
  }

  return false;
}

function showConfigPortalBox (pboxid) {
  var box = xGetElementById("config"+pboxid);

  if (!box) {
    if(!evalXrequest("configbox=1&pboxid="+pboxid, xGetElementById("edit"+pboxid))) {
      return false;
    }
  } else {
    animateOpen(box);
    return false;
  }

  return true;
}

function hideConfigPortalBox (pboxid) {
  var box = xGetElementById("config"+pboxid);
  if (box) {
    fadeOut(box);
  }
  return false;
}

function savePortalBoxConfig (pboxid) {
  // check to see if this is an actual form instead of us wanting to do an XML HTTP request
  var formelements = xGetElementById("box_config_elements"+pboxid);
  if (formelements) {
    var elementlist = formelements.value.split(',');
    var postdata = "saveconfig=1&pboxid="+pboxid+"&";
    var valuesfound = false;
    for(var i=0; i<elementlist.length; i++) {
      var element = xGetElementById(elementlist[i]+pboxid);
      var value = "";
      if (element) {
        if (element.type == 'checkbox') {
          value = element.checked ? "1" : "0";
        } else {
          value = escape(element.value);
        }

        // if min and max values defined, check them
        var minvalue = element.getAttribute('min');
        var maxvalue = element.getAttribute('max');
        if (minvalue && maxvalue) {
          element.value = parseInt(element.value);
          if (element.value > parseInt(maxvalue) || element.value < parseInt(minvalue)) {
            alert("You must enter a value between "+minvalue+" and "+maxvalue+".");
            return false; // do not do submit, let the user correct their mistake
          }
        }
        postdata += elementlist[i] + "=" + value + "&";
        valuesfound = true;
      }
    }
    if (valuesfound) {
      //remove trailing "&"
      postdata = postdata.substr(0, postdata.length-1);
      return evalXrequest(postdata, xGetElementById("pbox"+pboxid));
    }
  }

  return true;
}

function centerBoxX (obj) {
  xLeft(obj, (xClientWidth()/2) - (xWidth(obj))/2);
}

function xRight (obj) {
  if (obj.style.position != "absolute") {
    return xLeft(obj) + xWidth(obj);
  } else {
    return xPageX(obj) + xWidth(obj);
  }
}
function xBottom (obj) {
  if (obj.style.position != "absolute") {
    return xTop(obj) + xHeight(obj);
  } else {
    return xPageY(obj) + xHeight(obj);
  }
}

// update the date/time for update box so that it's correct for the browser
function portal_settime() {
  now = new Date();
  if (! now) return true;

  var year_field = xGetElementById('update_year');
  var mon_field = xGetElementById('update_mon');
  var day_field = xGetElementById('update_day');
  var hour_field = xGetElementById('update_hour');
  var min_field = xGetElementById('update_min');

  if (!year_field || !mon_field || !day_field || !hour_field || !min_field)
    return true;

  year_field.value = now.getYear() < 1900 ? now.getYear() + 1900 : now.getYear();
  mon_field.value = now.getMonth() + 1;
  day_field.value = now.getDate();
  hour_field.value = now.getHours();
  min_field.value = now.getMinutes();

  return true;
}


function openConfigMenu() {
  var configbar = xGetElementById('PortalConfigMenuBar');
  var configbuttonbar = xGetElementById('PortalConfigButtonBar');

  if (!configbar || !configbuttonbar) return true;

  showBox(configbar);
  hideBox(configbuttonbar);

  return false;
}

function hideMe(e) {
  xDisplay(e, 'none');
}

function closeConfigMenu() {
  var configbar = xGetElementById('PortalConfigMenuBar');
  var configbuttonbar = xGetElementById('PortalConfigButtonBar');
  var content = xGetElementById('PortalContentContainer');
  if (!configbar || !content || !configbuttonbar) return;

  hideBox(configbar);
  // make sure all open menus are closed
  hidePortalMenu();
  showBox(configbuttonbar);
}

//change the opacity for different browsers
function changeOpac(opacity, id) {
  var e =  xGetElementById(id);
  if (e && xDef(e.style)) {
    var object = e.style;
    if (object) {
      //reduce flicker
      if (opacity == 1 && (navigator.userAgent.indexOf('Gecko') != -1 && navigator.userAgent.indexOf('Safari') == -1)) opacity = 99.99;

      object.filter = "alpha(opacity=" + opacity * 100 + ")";
      object.opacity = opacity;
    }
  }
}

function updateAddPortalModuleMenu(e) {
  var finish_callback = function (ops) {
    var menuhtml = portalMenuHtmlFromOps(ops, 'addbox');

    if (menuhtml === null) {
      alert("Error retrieving menu.");
      return;
    }

    add_portal_module_menu_html = menuhtml;
    var menuelement = getPortalMenu('addbox');

    // no sense causing flicker on the box if it isn't changing
    if (menuelement && menuelement.innerHTML != menuhtml) {
      menuelement.innerHTML = menuhtml;
    }
  };

  xStopPropagation(e);

  return jsonXrequest("getmenu=1&menu=addbox", null, finish_callback);
}

function dropDownMenu(e, menu) {
  // no other menus yet
  if (menu != 'addbox') {
    alert("No such menu " + menu);
    return true;
  }

  // do we already have the menu contents loaded?
  if (add_portal_module_menu_html) {
    doDropDownMenu(e, add_portal_module_menu_html);
    return false;
  }

  var finish_callback = function (ops) {
    var menuhtml = portalMenuHtmlFromOps(ops, menu);
    if (menuhtml)
      doDropDownMenu(e, menuhtml);
    else
      alert("Error retrieving menu.");
  };

  return jsonXrequest("getmenu=1&menu="+menu, null, finish_callback);
}

function doDropDownMenu(e, menuHTML) {
  var menuBox = xGetElementById('PortalConfigMenu');

  if (!menuBox) {
    menuBox = xCreateElement('div');
  }

  if (!xDef(menuBox))
    return;

  if (menuBox.isOpen) {
    hidePortalMenu('addbox');
    return;
  }

  xAppendChild(document.body, menuBox);
  menuBox.innerHTML = menuHTML;
  menuBox.id = "PortalConfigMenu";
  menuBox.className = "DropDownMenu";
  menuBox.newRight = xRight(menuBox);
  menuBox.newBottom = xBottom(menuBox);

  fadeIn(menuBox);
  xTop(menuBox, xPageY(e) + xHeight(e));
  xLeft(menuBox, xPageX(e) - xWidth(menuBox) + xWidth(e));

  menuBox.isOpen = 1;

  /* var addbutton = xGetElementById("AddPortalMenuButtonImage");
  if (addbutton && Site.imgprefix) {
    addbutton.src = Site.imgprefix + "/portal/PortalAddButtonSelected.gif";
    }*/

  // keep menu up to date
  updateAddPortalModuleMenu();
}

function getPortalMenu(menu) {
  return xGetElementById('PortalConfigMenu');
}

function hidePortalMenu(menu) {
  var menuelement = getPortalMenu(menu);

  if (menuelement && menuelement.isOpen) {

    var menuId = menuelement.id;
    fadeOut('PortalConfigMenu', 500, function () {
      var el = xGetElementById(menuId);
      if (el) el.isOpen = 0;
      xVisibility(menuId, false);
    });

    /* var addbutton = xGetElementById("AddPortalMenuButtonImage");
    if (addbutton && Site.imgprefix) {
      addbutton.src = Site.imgprefix + "/portal/PortalAddButton.gif";
      }*/
  }
}

function showAddPortalBoxMenu() {
  return dropDownMenu(xGetElementById('AddPortalMenuButton'), 'addbox');
}

function movePortalBoxUp(pboxid) {
  var box = xGetElementById("pbox"+pboxid);

  if (!box) return true;

  var prevbox = xPrevSib(box);
  if (prevbox) {
    swapnodes(prevbox, box);
  }

  return evalXrequest ("movebox=1&pboxid="+pboxid+"&up=1");
}

function movePortalBoxDown(pboxid) {
  var box = xGetElementById("pbox"+pboxid);

  if (!box) return true;

  var nextbox = xNextSib(box);
  if (nextbox) {
    swapnodes(nextbox, box);
  }

  return evalXrequest ("movebox=1&pboxid="+pboxid+"&down=1");
}

function movePortalBoxToCol(pboxid, col, boxcolpos) {
  var box = xGetElementById("pbox"+pboxid);
  var colelement = xGetElementById("PortalCol"+col);
  if (!boxcolpos)
    boxcolpos = "";

  if (colelement && box) {
    xAppendChild(colelement, box);
    return evalXrequest ("movebox=1&pboxid="+pboxid+"&boxcol="+col+"&boxcolpos="+boxcolpos);
  }
  return true;
}

function swapnodes (orig, to_swap) {
  var orig_pn = xParent(orig, true);
  var to_swap_pn = xParent(to_swap, true);
  var orig_next_sibling = xNextSib(orig);
  var to_swap_next_sibling = xNextSib(to_swap);
  if (!to_swap_pn || !orig_pn) {
    return;
  }

  // if next to each other
  if ( orig_next_sibling == to_swap ) {
    orig_pn.insertBefore(to_swap, orig);
    return;
  } else if ( to_swap_next_sibling == orig ) {
    orig_pn.insertBefore(orig, to_swap);
    return;
  }

  to_swap_pn.removeChild(to_swap);
  orig_pn.removeChild(orig);

  if (xDef(orig_next_sibling))
    orig_pn.insertBefore(to_swap, orig_next_sibling);
  else
    orig_pn.appendChild(to_swap);

  if (xDef(to_swap_next_sibling))
    to_swap_pn.insertBefore(orig, to_swap_next_sibling);
  else
    to_swap_pn.appendChild(orig);
}

function swapBoxes(pboxid1, pboxid2) {
  var e1 = xGetElementById("pbox"+pboxid1);
  var e2 = xGetElementById("pbox"+pboxid2);

  if (e1 && e2) {
    swapnodes(e1,e2);
  }
}

function updatePortalBox(pboxid) {
  var pbox = xGetElementById("pbox"+pboxid);

  if (!pbox) return true;

  return evalXrequest("updatebox=1&pboxid="+pboxid, xGetElementById("refresh"+pboxid));
}

function reloadPortalBox(pboxid) {
  // don't let user double-click portal update
  if (!box_reloading[pboxid]) {
    box_reloading[pboxid] = 1;
    return updatePortalBox(pboxid);
  }

  return false;
}

function regEvent (target, evt, func) {
  if (! target) return;
  if (target.attachEvent)
    target.attachEvent("on"+evt, func);
  if (target.addEventListener)
    target.addEventListener(evt, func, false);
}

function hideBox (e) {
  var target = xGetElementById(e);
  var targetId = target.id;
  fadeOut(target, 500, function () { xDisplay(targetId, 'none'); });
}
function showBox (e) {
  var target = xGetElementById(e);

  xDisplay(target, 'block');
  xShow(target);

  if (xDef(target.oldwidth) && target.oldwidth > 0)
    xWidth(target, target.oldwidth);

  if (xDef(target.oldheight) && target.oldheight > 0)
    xHeight(target, target.oldheight);
}

function animateClose(target, speed) {
  target = xGetElementById(target);
  fadeOut(target, speed / 1.5, "1;");
  animateCollapse(target, speed);
}

function animateOpen(target, speed) {
  target = xGetElementById(target);
  fadeIn(target, speed);
}

function fadeIn(target, speed) {
  var targetelement = xGetElementById(target);
  if (!speed) speed = 500;

  if (portalFading[targetelement.id]) {
    showBox(targetelement);
    return;
  }

  showBox(targetelement);

  var opp = 0.0;

  var fadeInCallback = function () {
    opp += 0.10;

    if (opp <= 1) {
      changeOpac(opp, targetelement);
      window.setTimeout(fadeInCallback, 1000/speed);
    } else {
      portalFading[targetelement.id] = 0;
    }
  };

  if (Site.doFade) {
    portalFading[targetelement.id] = 1;
    changeOpac(0.0, targetelement);
    fadeInCallback();
  }
}

// callback must be a function (no longer a string that goes through
// eval — CSP script-src without unsafe-eval blocks eval()).
function fadeOut(target, speed, callback) {
  var targetelement = xGetElementById(target);
  var targetid = targetelement.id;

  if (!speed) speed = 500;

  if (!callback)
    callback = function () { hideMe(targetid); };

  var fadedelta = 0.05;

  if (Site.doFade) {
    var opp = 1.0;

    var fadeOutCallback = function () {
      opp -= fadedelta;

      if (opp >= 0) {
        changeOpac(opp, targetelement);
        window.setTimeout(fadeOutCallback, 1000/speed);
      } else {
        portalFading[targetelement.id] = 0;
        callback();
      }
    };

    if (!portalFading[targetelement.id]) {
      fadeOutCallback();
      portalFading[targetelement.id] = 1;
    }

  } else {
    callback();
  }
}

function animateCollapse(target, speed, callback) {
  var targetelement = xGetElementById(target);

  if (!callback)
    callback = function () { hideMe(targetelement); };

  if (portalAnimating)
    callback();

  if (xHeight(targetelement)>0) {
    if (!speed) speed = 500;

    targetelement.oldheight = xHeight(targetelement);
    targetelement.oldwidth = xWidth(targetelement);

    if (Site.doAnimate) {
      xSlideCornerTo2(targetelement, "se", xRight(targetelement), xTop(targetelement), speed);
      targetelement.onslideend = callback;
    } else {
      callback();
    }
  } else {
    callback();
  }
}

// xSlideCornerTo, Copyright 2005 Michael Foster (Cross-Browser.com)
// Part of X, a Cross-Browser Javascript Library, Distributed under the terms of the GNU LGPL

function xSlideCornerTo2(e, corner, targetX, targetY, totalTime)
{
  if (!(e=xGetElementById(e))) return;
  if (!e.timeout) e.timeout = 25;
  e.xT = targetX;
  e.yT = targetY;
  e.slideTime = totalTime;
  e.corner = corner.toLowerCase();
  e.stop = false;
  switch(e.corner) { // A = distance, D = initial position
  case 'nw': e.xA = e.xT - xLeft(e); e.yA = e.yT - xTop(e); e.xD = xLeft(e); e.yD = xTop(e); break;
  case 'sw': e.xA = e.xT - xLeft(e); e.yA = e.yT - (xTop(e) + xHeight(e)); e.xD = xLeft(e); e.yD = xTop(e) + xHeight(e); break;
  case 'ne': e.xA = e.xT - (xLeft(e) + xWidth(e)); e.yA = e.yT - xTop(e); e.xD = xLeft(e) + xWidth(e); e.yD = xTop(e); break;
  case 'se': e.xA = e.xT - (xLeft(e) + xWidth(e)); e.yA = e.yT - (xTop(e) + xHeight(e)); e.xD = xLeft(e) + xWidth(e); e.yD = xTop(e) + xHeight(e); break;
  default: alert("xSlideCornerTo: Invalid corner"); return;
  }
  if (e.slideLinear) e.B = 1/e.slideTime;
  else e.B = Math.PI / (2 * e.slideTime); // B = period
  var d = new Date();
  e.C = d.getTime();
  if (!e.moving) _xSlideCornerTo2(e);
}

function _xSlideCornerTo2(e)
{
  if (!(e=xGetElementById(e))) return;
  var now, seX, seY;
  now = new Date();
  t = now.getTime() - e.C;
  if (e.stop) { e.moving = false; e.stop = false; return; }
  else if (t < e.slideTime) {
    portalAnimating = 1;
    // setTimeout with a function closure — the string form
    // ("_xSlideCornerTo2('"+e.id+"')") is blocked under CSP
    // script-src without 'unsafe-eval'.
    var slideId = e.id;
    setTimeout(function () { _xSlideCornerTo2(slideId); }, e.timeout);

    s = e.B * t;
    if (!e.slideLinear) s = Math.sin(s);

    newX = Math.round(e.xA * s + e.xD);
    newY = Math.round(e.yA * s + e.yD);
  }
  else { newX = e.xT; newY = e.yT; }
  seX = xRight(e);
  seY = xBottom(e);
  switch(e.corner) {
  case 'nw': xMoveTo(e, newX, newY); xResizeTo(e, seX - xLeft(e), seY - xTop(e)); break;
  case 'sw': if (e.xT != xLeft(e)) { xLeft(e, newX); xWidth(e, seX - xLeft(e)); } xHeight(e, newY - xTop(e)); break;
  case 'ne': xWidth(e, newX - xLeft(e)); if (e.yT != xTop(e)) { xTop(e, newY); xHeight(e, seY - xTop(e)); } break;
  case 'se': xWidth(e, newX - xLeft(e)); xHeight(e, newY - xTop(e)); break;
  default: e.stop = true;
  }
  e.moving = true;
  if (t >= e.slideTime) {
    e.moving = false;
    if (e.onslideend) e.onslideend();
    e.onslideend=null;
    portalAnimating = 0;
  }
}

// handle mouse movement on portal boxes. if mouse is in the box then
// show the move buttons, otherwise hide them
function portalMouseMove (evt) {
  Event.prep(evt);

  if (!evt.target)
    return true;

  var ancestors = DOM.getAncestorsByClassName(evt.target, "PortalBox", true);
  // does the event have PortalBox as an ancestor? if so show the controls
  if (ancestors.length) {
    // Show controls
    portalShowControls(ancestors[0]);
  } else {
    portalHideControls();
  }

  return true;
}

function portalShowControls (box) {
  if (!box) return;

  var pboxid = box.getAttribute("pboxid");
  if (!pboxid) return;

  if (pboxid != boxControlsVisible) portalHideControls();

  var controls = xGetElementById("PortalBoxMoveButtons"+pboxid);

  if (!controls) return;

  xVisibility(controls, true);

  boxControlsVisible = pboxid;
}

function portalHideControls () {
  if (!boxControlsVisible) return;

  var boxes = DOM.filterElementsByClassName(document.getElementsByTagName("div"), "PortalBox");
  if (!boxes.length) return;

  for (var i=0; i<boxes.length; i++) {
    var box = boxes[i];
    if (!box) return;

    var pboxid = box.getAttribute("pboxid");
    if (!pboxid) return;

    var controls = xGetElementById("PortalBoxMoveButtons"+pboxid);

    if (!controls) return;

    xVisibility(controls, false);
  }

  boxControlsVisible = null;
}

// set up some events
function portalRegEvent (target, evt, func) {
  if (! target)
    return;

  if (target.attachEvent)
    target.attachEvent("on"+evt, func);
  if (target.addEventListener)
    target.addEventListener(evt, func, false);
}

if (document.getElementById) {
  portalRegEvent(window, "load", setupPortal);
  portalRegEvent(document, "click", portalDoClick);
}
