/* 
$Id: Test.js,v 1.1 2008/03/12 20:03:09 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


App.singletonConstructor =
Editor.Test = new Class( App, {    
    initComponents: function() {
        arguments.callee.applySuper( this, arguments );
        this.editor = new Editor( "editor" );
        this.addComponent( this.editor );
    },
    
    
    destroyObject: function() {
        this.editor = null;
        this.editorToolbar = null;
        arguments.callee.applySuper( this, arguments );
    }
} );
