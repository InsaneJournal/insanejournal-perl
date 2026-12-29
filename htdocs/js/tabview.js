// A little tag object. Just specify the classnames for
// the tab and the selected tab and it handles the rest
TabView = new Class(View, {
  init: function (viewOpts, tabOpts) {
    TabView.superClass.init.apply(this, [viewOpts]);

    this.selected = false;

    this.content = tabOpts.content || "";
    this.tabClass = tabOpts.tabClass || "";
    this.tabSelectedClass = tabOpts["tabSelectedClass"] || "";
    this.contentRenderer = tabOpts["contentRenderer"] || null;
    this.clickHandler = tabOpts["clickHandler"] || null;

    this.render();
    DOM.addEventListener(this.view, "click", this.onClick.bindEventListener(this));
  },

  onClick: function (evt) {
    Event.stop(evt);

    var parentTab = evt.target.parentTab;
    if (!parentTab)
      return;

    parentTab.selected = true;
    parentTab.render();

    if (this.clickHandler)
      this.clickHandler(this);
  },

  setClickHandler: function (callback) {
    this.clickHandler = callback;
  },

  deselect: function () {
    this.selected = false;
    this.render();
  },

  select: function () {
    this.selected = true;
    this.render();
  },

  setContent: function (content) {
    this.content = content;
    this.render();
  },

  setContentRenderer: function (renderer) {
    this.contentRenderer = renderer;
    this.render();
  },

  render: function () {
    this.view.innerHTML = "";

    DOM.addClassName(this.view, this.tabClass);

    if (this.selected)
      DOM.addClassName(this.view, this.tabSelectedClass);
    else
      DOM.removeClassName(this.view, this.tabSelectedClass);

    if (this.contentRenderer)
      this.view.innerHTML = this.contentRenderer();
    else
      this.view.innerHTML = this.content;

    this.view.parentTab = this;
  }
});
