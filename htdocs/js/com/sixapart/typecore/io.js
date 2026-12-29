/* 
$Id: io.js,v 1.1 2008/03/12 20:03:07 lj Exp $

Copyright Six Apart, Ltd. All rights reserved.
Redistribution and use in source and binary forms is
subject to the Six Apart JavaScript license:

https://code.sixapart.com/svn/js/trunk/LICENSE.txt
*/


with( namespace( "com.sixapart.typecore" ) )
with( namespace( "com.sixapart.typecore.io" ) ) {


/* fallback for IE6 and below */

if( !defined( __global__.XMLHttpRequest ) ) {
    __global__.XMLHttpRequest = function() {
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


} /* namespace */
