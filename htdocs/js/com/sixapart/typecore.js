/* 
$Id: typecore.js,v 1.1 2008/03/12 20:03:07 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


/* bit of hackery to set up environment */

(function() {
    var __global__ = this;
    
    var declare = function( n, r ) {
        var ps = n.split( "." );
        var o = r || __global__;
        for( var i = 0; i < ps.length; i++ ) {
            var p = ps[ i ];
            if( o[ p ] === undefined )
                o[ p ] = {};
            o = o[ p ];
        }
        return o;
    };
    
    var namespace = function( n, r ) {
        var o = declare( n, r );
        o.__scope__ = o;
        return o;
    }
    
    var log = function() {};
    log.debug = log.warn = log.error = function() {};
    
    with( namespace( "com.sixapart.typecore.lang" ) ) {
        __scope__.__global__ = __global__;
        __scope__.declare = declare;
        __scope__.namespace = namespace;
    }
    
    /* ack! global namespace pollution! */
    __global__.namespace = namespace;
    __global__.log = log;
})();


with( namespace( "com.sixapart.typecore.lang" ) ) {
    

/* utility functions */

__scope__.defined = function( x ) {
    return x === undefined ? false : true;
};


__scope__.exists = function( x ) {
    return (x === undefined || x === null) ? false : true;
};


__scope__.truth = function( x ) {
    return (x && x != "0") ? true : false; /* because "0" evaluates to true in javascript */
};


__scope__.finite = function( x ) {
    return isFinite( x ) ? x : 0;
};


__scope__.finiteInt = function( x, b ) {
    return finite( parseInt( x, b ) );
};


__scope__.finiteFloat = function( x ) {
    return finite( parseFloat( x ) );
};


__scope__.max = function() {
    var a = arguments;
    var n = a[ 0 ];
    for( var i = 1; i < a.length; i++ )
        if( a[ i ] > n )
            n = a[ i ];
    return n;
};


__scope__.min = function() {
    var a = arguments;
    var n = a[ 0 ];
    for( var i = 1; i < a.length; i++ )
        if( a[ i ] < n )
            n = a[ i ];
    return n;
};


__scope__.extend = function( o ) {
    var a = arguments;
    for( var i = 1; i < a.length; i++ ) {
        var s = a[ i ];
        for( var p in s ) {
            try {
                if( !defined( o[ p ] ) && (!s.hasOwnProperty || s.hasOwnProperty( p )) )
                    o[ p ] = s[ p ];
            } catch( e ) {}
        }
    }
    return o;
};


__scope__.override = function( o ) {
    var a = arguments;
    for( var i = 1; i < a.length; i++ ) {
        var s = a[ i ];
        for( var p in s ) {
            try {
                if( !s.hasOwnProperty || s.hasOwnProperty( p ) )
                    o[ p ] = s[ p ];
            } catch( e ) {}
        }
    }
    return o;
};


/* functions */

Function.stub = function() {};


extend( Function.prototype, {
    bind: function( o ) {
        var m = this;
        return function() {
            return m.apply( o, arguments );
        };
    },
    
    
    applySuper: function( o, args ) {
        return this.__super__.apply( o, args || [] );
    },
    
    
    callSuper: function( o ) {
        var args = [];
        for( var i = 1; i < arguments.length; i++ )
            args.push( arguments[ i ] );
        return this.__super__.apply( o, args );
    }
} );


/* class factory */

__scope__.__indirectObjects__ = [];


__scope__.Class = function( sc, st ) { /* note API change from earlier versions of this! */
    var callee = arguments.callee;
    
    var c = function( s ) {
        this.constructor = arguments.callee;
        if( s === callee.__SUBCLASS__ )
            return;
        this.init.apply( this, arguments );
    };
    
    override( c, callee );
    sc = sc || Object;
    override( c, sc );
    override( c, st );
    c.__super__ = sc;
    c.superClass = sc.prototype;
    
    c.prototype = sc === Object ? new sc() : new sc( callee.__SUBCLASS__ );
    extend( c.prototype, callee.prototype );
    var a = arguments;
    for( var i = 2; i < a.length; i++ )
        override( c.prototype, a[ i ] );
    c.prototype.constructor = sc; /* the above override could blow this away */
    
    for( var p in c.prototype ) {
        var m = c.prototype[ p ];
        if( typeof m != "function" || defined( m.__super__ ) )
            continue;
        m.__super__ = null;
        var pr = c.prototype;
        while( pr && !m.__super__ ) {
            if( pr === pr.constructor.prototype )
                break;
            pr = pr.constructor.prototype;
            var s = pr[ p ];
            if( defined( s ) && typeof s == "function" )
                m.__super__ = s;
        }
    }
    
    return c;
};


extend( Class, {
    __SUBCLASS__: {},
    
    
    initSingleton: function() {
        if( this.singleton )
            return this.singleton;
        var c = this.singletonConstructor || this;
        this.singleton = new c();
        return this.singleton;
    }
} );


Class.prototype = {
    init: function() {},
    
    
    destroy: function() {
        try {
            if( this.indirectIndex )
                TypeCore.__indirectObjects__[ this.indirectIndex ] = undefined;
            delete this.indirectIndex;
        } catch( e ) {}
        
        for( var p in this ) {
            try {
                if( this.hasOwnProperty( p ) )
                    delete this[ p ];
            } catch( e ) {}
        }
    },
    
    
    getBoundMethod: function( mn ) {
        return this[ mn ].bind( this );
    },
    
    
    getIndirectIndex: function() {
        if( !defined( this.indirectIndex ) ) {
            this.indirectIndex = __indirectObjects__.length;
            __indirectObjects__.push( this );
        }
        return this.indirectIndex;
    },
    
    
    getIndirectMethod: function( mn ) {
        if( !this.indirectMethods )
            this.indirectMethods = {};
        var m = this[ mn ];
        if( typeof m != "function" )
            return undefined;
        var indirectIndex = this.getIndirectIndex();
        if( !this.indirectMethods[ mn ] ) {
            this.indirectMethods[ mn ] = new Function(
                "var o = com.sixapart.typecore.lang.__indirectObjects__[" + indirectIndex + "];" +
                "return o['" + mn + "'].apply( o, arguments );"
            );
        }
        return this.indirectMethods[ mn ];
    }
};


} /* namespace */



/* TODO: Move these two remaining pieces */

/* ajax */

if( !defined( window.XMLHttpRequest ) ) {
    window.XMLHttpRequest = function() {
        var h = [
            "Microsoft.XMLHTTP",
            "MSXML2.XMLHTTP.5.0",
            "MSXML2.XMLHTTP.4.0",
            "MSXML2.XMLHTTP.3.0",
            "MSXML2.XMLHTTP"
        ];
        
        for( var i = 0; i < h.length; i++ ) {
            try {
                return new ActiveXObject( h[ i ] );
            } catch( e ) {}
        }
        
        return undefined;
    };
}


/* unique id generator */

TypeCore.Unique = {
    length: 0,
    
    id: function() {
        return ++this.length;
    }
};
