# $Id: Error.pm,v 1.2 2008/03/10 18:43:43 lj Exp $

package TheSchwartz::Error;
use strict;
use base qw( Data::ObjectDriver::BaseObject );

__PACKAGE__->install_properties({
               columns     => [ qw( jobid funcid message error_time ) ],
               datasource  => 'error',
           });

1;
