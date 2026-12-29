/*
  This is a class which you can attach to a checkbox element.
  When that element is clicked, it will toggle every checkbox
  with a specified classname to be the same as the checkbox that was
  clicked.

  $Id: checkallbutton.js,v 1.1 2006/07/22 19:46:15 lj Exp $
*/

CheckallButton = new Class(Object, {

  // opts:
  //  class => what class all of the checkboxes have
  //  button => the "check all" button element
  //  parent => [optional] only check boxes that are children of this element
  init: function (opts) {
    CheckallButton.superClass.init.apply(arguments);

    this.button = opts["button"];
    this.className = opts["class"];
    this.parent = opts["parent"];
    this.attachEvents();
  },

  attachEvents: function () {
    if (!this.button || !this.className)
      return;

    DOM.addEventListener(this.button, "click", this.buttonClicked.bindEventListener(this));
  },

  buttonClicked: function (e) {
    if (!this.button || !this.className)
      return;

    var parent = this.parent;
    if (!parent)
      parent = document;

    var viewObjects = parent.getElementsByTagName("*");
    var boxes = DOM.filterElementsByClassName(viewObjects, this.className) || [];

    var checkallBox = this.button;

    for (var i = 0; i < boxes.length; i++) {
      var box = boxes[i];

      if (!box)
        continue;

      if (box.checked == checkallBox.checked) continue;

      // Use HTMLElement.click() — it both toggles the native checkbox
      // state AND fires registered click listeners (so the
      // SelectableTable row-click handler still updates the row's
      // "Selected" class and selectedElements list). The previous
      // implementation dispatched a synthetic MouseEvent, which in
      // modern browsers does not trigger the default action on form
      // controls (the spec requires isTrusted=true) — the box stayed
      // unchecked even though listeners fired.
      try {
        box.click();
      } catch (err) { /* ignore — best-effort */ }
    }
  }
});
