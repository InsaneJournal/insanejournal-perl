/* 
$Id: Core.js,v 1.1 2008/03/12 20:03:07 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


declare( "TypeCore.Compat" );


TypeCore.Compat.Core = {
    init: function() {
        /* copy TypeCore methods & classes to top-level namespace */
        extend( window, TypeCore );
        
        /* event listeners moved from DOM into Event */
        DOM.addEventListener = Event.addListener;
        DOM.removeEventListener = Event.removeListener;
        
        /* DOM */
        $ = DOM.getElement;
    }
};


TypeCore.Compat.Core.init();
