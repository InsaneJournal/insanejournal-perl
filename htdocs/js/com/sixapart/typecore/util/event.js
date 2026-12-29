/* 
$Id: event.js,v 1.1 2008/03/12 20:03:07 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


with( namespace( "com.sixapart.typecore" ) )
with( namespace( "com.sixapart.typecore.lang" ) )
with( namespace( "com.sixapart.typecore.util.event" ) ) {


declare( "Event" );


extend( Event, {
    stop: function( ev ) {
        ev = ev || this;
        if( ev === Event )
            ev = window.event;

        // w3c
        if( ev.preventDefault )
            ev.preventDefault();
        if( ev.stopPropagation )
            ev.stopPropagation();

        // ie
        try {
            ev.cancelBubble = true;
            ev.returnValue = false;
        } catch( e ) {}

        return false;
    },


    prep: function( ev ) {
        ev = ev || window.event;
        if( !defined( ev.stop ) )
            ev.stop = this.stop;
        if( !defined( ev.target ) )
            ev.target = ev.srcElement;
        if( !defined( ev.relatedTarget ) ) {
            ev.relatedTarget = (event.type == "mouseover" || event.type == "mouseenter")
                ? ev.fromElement
                : ev.toElement;
        }
        return ev;
    },
    
    
    
    addListener: function( o, en, f, uc ) {
        try {
            if( o.addEventListener )
                o.addEventListener( en, f, uc );
            else if( o.attachEvent )
                o.attachEvent( "on" + en, f );
            else
                o[ "on" + en ] = f;
        } catch( e ) {}
    },


    removeListener: function( o, en, f, uc ) {
        try {
            if( o.removeEventListener )
                o.removeEventListener( en, f, uc );
            else if( o.detachEvent )
                o.detachEvent( "on" + en, f );
            else
                o[ "on" + en ] = undefined;
        } catch( e ) {}
    }
} );


try { Event.prototype.stop = Event.stop; }
catch( e ) {}


/* uses double closure to theoretically work around IE 6 memory leak */
extend( Function.prototype, {
    bindEventListener: function( o ) {
        var m = this;
        return function( e ) {
            try {
                event = Event.prep( e );
            } catch( e ) {}
            return m.call( o, e );
        };
    }
} );


__proto__.Listener = {
    getEventListener: function( mn ) {
        return this[ mn ].bindEventListener( this );
    },
    
    
    getIndirectEventListener: function( mn ) {
        if( !this.indirectEventListeners )
            this.indirectEventListeners = {};
        var m = this[ mn ];
        if( typeof m != "function" )
            return undefined;
        var indirectIndex = this.getIndirectIndex();
        if( !this.indirectEventListeners[ mn ] ) {
            this.indirectEventListeners[ mn ] = new Function( "event",
                "try { event = Event.prep( event ); } catch( e ) {}" +
                "var o = com.sixapart.typecore.lang.__indirectObjects__[" + indirectIndex + "];" +
                "return o['" + mn + "'].call( o, event );"
            );
        }
        return this.indirectEventListeners[ mn ];
    }
};


} /* namespace */
