/* 
$Id: Observable.js,v 1.1 2008/03/12 20:03:07 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


with( TypeCore ) {


Observable = new Class( Object, {
    init: function() {
        this.observers = [];
    },
    
    
    destroy: function() {
        this.observers.length = 0;
        this.observers = undefined;
    },
    
    
    addObserver: function( object ) {
        this.observers.add( object.getIndirectIndex() );
    },
    
    
    removeObserver: function( object ) {
        this.observers.remove( object.getIndirectIndex() );
    },
    
    
    broadcastToObservers: function() {
        var args = Array.fromPseudo( arguments );
        var methodName = args.shift();
        for( var i = 0; i < this.observers.length; i++ ) {
            var observer = indirectObjects[ this.observers[ i ] ];
            if( observer[ methodName ] )
                observer[ methodName ].apply( observer, args );
        }
    },
    
    
    /* non blocking broadcast. used in event chains where speed is key */
    broadcastToObserversNB: function() {
        var args = Array.fromPseudo( arguments );
        var methodName = args.shift();
        for( var i = 0; i < this.observers.length; i++ ) {
            if( indirectObjects[ this.observers[ i ] ][ methodName ] ) {
                var _ob = indirectObjects[ this.observers[ i ] ];
                var method = _ob[ methodName ];
                new Timer( function() { method.apply( _ob, args ); }, (i * 10) + 10, 1 );
            }
        }
    }
});


} /* with( TypeCore ) */
