#!/usr/bin/perl

package LJ::Portal;

use strict;

use lib "$ENV{LJHOME}/cgi-bin";
use LJ::Portal::Config;
use LJ::Portal::Box;

sub new {
    my LJ::Portal $self = shift;

    bless $self, "LJ::Portal";
    return $self;
}


# Make sure that there is a typeid loaded for $class, and
# insert one into the DB if none exists.
# also loads typemaps from DB into $LJ::PORTAL_TYPEMAP

# args: portal classname to look up ID for
sub load_box_typeid {
    my ($self, $class) = @_;

    die "No portal box class defined" unless $class;

    # is it process-cached?
    return 1 if $LJ::PORTAL_TYPEMAP{$class};

    # is it memcached?
    my $memcached_typemap = LJ::MemCache::get("portal_typemap");
    if ($memcached_typemap) {
        # process-cache it
        %LJ::PORTAL_TYPEMAP = %$memcached_typemap;

        # if we have the class, we're cool
        return 1 if $LJ::PORTAL_TYPEMAP{$class};
    }

    my $dbr = LJ::get_db_reader();
    return undef unless $dbr;

    # load typemap from DB
    my $sth = $dbr->prepare("SELECT id, class_name FROM portal_typemap");
    return undef unless $sth;
    $sth->execute;

    while (my $idmap = $sth->fetchrow_hashref) {
        $LJ::PORTAL_TYPEMAP{$idmap->{'class_name'}} = $idmap->{'id'};
    }

    my $classid = $LJ::PORTAL_TYPEMAP{$class};

    # do we have this class's ID?
    if (!$classid) {
        my $dbh = LJ::get_db_writer();
        # box does not have an ID registered for itself in the DB
        # try to insert

        $dbh->do("INSERT IGNORE INTO portal_typemap (class_name) VALUES (?)",
                 undef, $class);

        if ($dbh->{'mysql_insertid'}) {
            # inserted fine, get ID
            $classid = $dbh->{'mysql_insertid'};
        } else {
            # race condition, try to select again
            $classid = $dbh->selectrow_array("SELECT id FROM portal_typemap WHERE class_name = ?",
                                           undef, $class)
                or die "Portal typemap should have found ID after race";
        }

        # we had better have a classid by now... big trouble if we don't
        die "Could not create typeid for portal module $class" unless $classid;

        # save new classid
        $LJ::PORTAL_TYPEMAP{$class} = $classid;
    }

    # memcache typeids
    LJ::MemCache::set("portal_typemap", \%LJ::PORTAL_TYPEMAP, 120);

    return $classid;
}

sub load_portal_boxes {
    my $self = shift;

    # eval so a stale @LJ::PORTAL_BOXES entry pointing at a retired
    # box class doesn't crash apache startup.
    foreach my $boxclass (@LJ::PORTAL_BOXES) {
        eval { require "LJ/Portal/Box/${boxclass}.pm"; 1 }
            or warn "LJ::Portal: skipping retired/missing box class "
                  . "'$boxclass' (\@LJ::PORTAL_BOXES): $@";
    }
}

sub get_close_button {
    return qq{<img src="$LJ::IMGPREFIX/portal/PortalConfigCloseButton.gif" width=19 height=19 title="Close" title="Close" valign="middle" />};
}

# get a little faq link and help icon
sub get_faq_link {
    my LJ::Portal $self = shift;
    my $faqkey = shift;

    return qq {
        <a href="$LJ::HELPURL{$faqkey}"><img src="$LJ::IMGPREFIX/help.gif" class="PortalFaqLink" title="Help" /></a>
    };
}

sub create_button {
    my LJ::Portal $self = shift;
    my ($text, $action) = @_;
    $text = LJ::ehtml($text);
    return qq{
        <div class="PortalButton" onmousedown="this.className='PortalButton PortalButtonMouseDown';" onclick="$action" onmouseup="this.className='PortalButton';">$text</div>
        };
}

###############################################################################
#
# JSON ops protocol
#
# Each action method returns an arrayref of declarative
# `{type => ..., ...}` ops. /portal/index.bml serializes them as JSON;
# portal.js's `jsonXrequest()` reads the ops list and dispatches each op
# against a small handler table — no eval, no `new Function` (CSP-safe).
# Each action method calls its matching `ops_for_*` helper below to
# produce its op list.
#
###############################################################################

sub ops_for_box_display {
    my LJ::Portal $self = shift;
    my ($id, $class_name, $inner_html, $parent) = @_;
    return [{
        type      => 'display_box',
        id        => $id,
        boxClass  => "$class_name PortalBox",
        innerHTML => $inner_html,
        parent    => $parent,
    }];
}

sub ops_for_box_update {
    my LJ::Portal $self = shift;
    my ($config, $box) = @_;
    my $pboxid = $box->pboxid;
    my $ops = [
        { type => 'update_box', pboxid => $pboxid + 0,
          innerHTML => $config->generate_box_insides($pboxid) },
        { type => 'box_reloading_clear', pboxid => $pboxid + 0 },
    ];
    if ($box->can('box_updated_ops')) {
        push @$ops, @{ $box->box_updated_ops || [] };
    }
    return $ops;
}

sub ops_for_box_titlebar_update {
    my LJ::Portal $self = shift;
    my ($config, $box) = @_;
    return [{
        type      => 'update_box_titlebar',
        pboxid    => $box->pboxid + 0,
        innerHTML => $config->generate_box_titlebar($box),
    }];
}

sub ops_for_config_box_update {
    my LJ::Portal $self = shift;
    my $box = shift;
    return [] unless $box;
    return [{
        type      => 'update_config_dialog',
        pboxid    => $box->pboxid + 0,
        innerHTML => $box->generate_box_config_dialog(1),
    }];
}

sub ops_for_fenster {
    my LJ::Portal $self = shift;
    my ($id, $class_name, $inner_html, $parent, $title) = @_;
    return [{
        type      => 'display_fenster',
        id        => $id,
        fensterClass => "$class_name PortalFenster",
        innerHTML => $inner_html,
        parent    => $parent,
        title     => $title,
    }];
}

### XML HTTP Request handlers
#
# Box actions are served by the `*_ops` variants (addbox_ops /
# configbox_ops / movebox_ops / etc.), which return declarative ops the
# client dispatches without eval; the /portal/index.bml dispatcher routes
# every POST to them.

sub getmenu {
    my LJ::Portal $self = shift;
    my ($portalconfig, $menu) = @_;

    my $returncode;

    if ($menu) {
        if ($menu eq 'addbox') {
            my @classes = $portalconfig->get_box_classes;

            my $addboxtitle = BML::ml('/portal/index.bml.addbox');

            $returncode .= qq{
                    <div class="DropDownMenuContent PortalMenuItem">
                    <table style="width:100%;" class="PortalMenuItem">
                };

            my $row = 0;
            @classes = sort { "LJ::Portal::Box::$a"->box_name cmp "LJ::Portal::Box::$b"->box_name } @classes;
            foreach my $boxclass (@classes) {
                my $fullboxclass = "LJ::Portal::Box::$boxclass";
                # if there can only be one of these boxes at a time and there
                # already is one, don't show it
                if ($portalconfig->get_box_unique($boxclass)) {
                    next if $portalconfig->find_box_by_class($boxclass);
                }

                # is this box hidden from users?
                # either box_hidden returns true or the box is in
                # @LJ::PORTAL_BOXES_HIDDEN
                if ( (@LJ::PORTAL_BOXES_HIDDEN && grep { $_ eq $boxclass }
                      @LJ::PORTAL_BOXES_HIDDEN) || ($fullboxclass->can('box_hidden') &&
                                                    $fullboxclass->box_hidden) ) {
                    next;
                }

                my $boxname = $fullboxclass->box_name;
                my $boxdesc = $fullboxclass->box_description;
                my $boxcol  = $portalconfig->get_box_default_col($boxclass);
                my $boxicon = $fullboxclass->box_icon;
                my $addlink = qq{href="$LJ::SITEROOT/portal/index.bml?addbox=1&boxtype=$boxclass&boxcol=$boxcol" onclick="if(addPortalBox('$boxclass', '$boxcol')) return true; hidePortalMenu('addbox'); return false;"};
                my $rowmod = $row % 2 + 1;
                $returncode .= qq{
                    <tr class="PortalMenuRow$rowmod PortalMenuItem">
                        <td class="PortalMenuItem">
                          <a $addlink class="PortalMenuItem">
                            $boxicon <span class="PortalBoxTitleText PortalMenuItem">$boxname</span>
                          </a>
                          <div class="BoxDescription PortalMenuItem">$boxdesc</div>
                        </td>
                        <td align="center" valign="middle" class="PortalMenuItem">
                          <a $addlink class="PortalMenuItem">
                              <img src="$LJ::IMGPREFIX/portal/AddIcon.gif" title="Add this module" width="25" height="25" class="PortalMenuItem" />
                          </a>
                        </td>
                        </tr>
                        <br/>};
                $row++;
            }

            my $resetask = LJ::ejs(BML::ml('/portal/index.bml.resetall'));

            $returncode .= qq {
                      <tr class="PortalMenuItem"><td colspan="2" class="PortalMenuItem">
                          <div id="PortalResetAllButton" class="PortalMenuItem">
                            <form action="$LJ::SITEROOT/portal/index.bml" method="POST" style="display: inline;">
                                <input type="Submit" value="Reset..." name="resetall" onclick="return askResetAll('$resetask');" />
                            </form>
                          </div>
                      </td></tr>
                    </table>
                </div>
            };
        }
    }
    # No alert-fallback emit here — getmenu is only called from
    # getmenu_ops (which wraps the result in a set_menu_html op) and
    # from the no-JS GET fallback in /portal/index.bml (which renders
    # the result as a page body). An empty body is the right thing
    # for "menu not specified" in both contexts.

    return $returncode;
}

###############################################################################
# JSON ops variants of the RPC methods above. Each *_ops returns an
# arrayref of declarative ops; the alert-on-error path emits a single
# `{type=>'alert', message=>'...'}` op. See the protocol header earlier
# in this file.
###############################################################################

# Convenience constructor for a single-op error alert. Mirrors the
# `alert("..."); ` strings the legacy path returns.
sub _alert_op {
    my ($class, $message) = @_;
    return [{ type => 'alert', message => $message }];
}

sub addbox_ops {
    my LJ::Portal $self = shift;
    my ($portalconfig, $boxtype, $boxcol) = @_;

    unless ($boxtype =~ /^\w+$/ && $boxcol =~ /^\w$/) {
        return LJ::Portal->_alert_op('Invalid box creation parameters.');
    }
    my $newbox = $portalconfig->add_box("$boxtype", $boxcol);
    return LJ::Portal->_alert_op('Could not create a box of that type.')
        unless $newbox;

    my $pboxid    = $newbox->pboxid;
    my $innerHTML = $portalconfig->generate_box_insides($pboxid);
    my $boxclass  = $newbox->box_class;
    my $ops = LJ::Portal->ops_for_box_display(
        "pbox$pboxid", "PortalBox $boxclass", $innerHTML, "PortalCol$boxcol",
    );

    # Update the arrows on the now-not-last box.
    my $prevbox = $portalconfig->prev_box($newbox);
    if ($prevbox) {
        push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $prevbox) };
    }

    # Refresh the add-module menu so the just-added box is removed
    # from the "unique" list, etc.
    push @$ops, { type => 'update_add_menu' };

    return $ops;
}

sub configbox_ops {
    my LJ::Portal $self = shift;
    my ($pboxid, $portalconfig, $jsmode) = @_;

    my $box = $portalconfig->get_box_by_id($pboxid);
    return LJ::Portal->_alert_op('Could not load box properties.') unless $box;

    my $configboxhtml = $box->generate_box_config_dialog($jsmode);

    return [
        @{ LJ::Portal->ops_for_fenster(
            "config$pboxid", 'PortalBoxConfig', $configboxhtml,
            "pbox$pboxid", "Configure " . $box->box_name,
        ) },
        # Position the just-opened config dialog relative to its parent box.
        { type => 'position_near', id => "config$pboxid", anchor => "pbox$pboxid" },
    ];
}

sub movebox_ops {
    my LJ::Portal $self = shift;
    my ($pboxid, $portalconfig, $boxcol, $boxcolpos, $moveUp, $moveDown) = @_;

    return [] unless ($boxcolpos || $moveUp || $moveDown || $boxcol =~ /^\w$/) && $pboxid;
    my $box = $portalconfig->get_box_by_id($pboxid);
    return [] unless $box;

    my $oldPrevBox = $portalconfig->prev_box($box);
    my $oldNextBox = $portalconfig->next_box($box);
    my $oldSwapBox;
    my $inserted = 0;

    if ($moveUp) {
        $oldSwapBox = $portalconfig->move_box_up($box);
    } elsif ($moveDown) {
        $oldSwapBox = $portalconfig->move_box_down($box);
    } elsif ($boxcolpos) {
        my $insertbeforebox = $portalconfig->find_box_by_col_order($boxcol, $boxcolpos + 1);
        if ($insertbeforebox && $boxcol ne $box->col) {
            $portalconfig->insert_box($box, $boxcol, $insertbeforebox->sortorder);
            $inserted = 1;
            $oldSwapBox = $insertbeforebox;
        } else {
            $oldSwapBox = $portalconfig->move_box($box, $boxcol);
        }
    } else {
        $oldSwapBox = $portalconfig->move_box($box, $boxcol);
    }

    my $ops = LJ::Portal->ops_for_box_titlebar_update($portalconfig, $box);
    push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $oldPrevBox) } if $oldPrevBox;
    push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $oldNextBox) } if $oldNextBox;

    if ($oldSwapBox) {
        if ($inserted) {
            # Insertion DOM move: pull the moved box's element out and
            # insert it before the swap-box element.
            push @$ops, {
                type     => 'move_before',
                pboxid   => $box->pboxid + 0,
                beforeId => 'pbox' . $oldSwapBox->pboxid,
            };
        } else {
            # Swap DOM positions.
            push @$ops, {
                type   => 'swap_boxes',
                aId    => 'pbox' . $box->pboxid,
                bId    => 'pbox' . $oldSwapBox->pboxid,
            };
        }
        push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $oldSwapBox) };
    }

    return $ops;
}

sub getmenu_ops {
    my LJ::Portal $self = shift;
    my ($portalconfig, $menu) = @_;
    return LJ::Portal->_alert_op('Menu not specified.') unless $menu;

    # Reuse the existing menu-html generator. The op carries the
    # fully-formed HTML; the client just sets it as innerHTML of the
    # menu container — no eval.
    my $html = LJ::Portal->getmenu($portalconfig, $menu);
    return [{ type => 'set_menu_html', menu => $menu, html => $html }];
}

sub saveconfig_ops {
    my LJ::Portal $self = shift;
    my ($portalconfig, $pboxid, $realform, $postvars) = @_;

    my $box = $portalconfig->get_box_by_id($pboxid);
    return LJ::Portal->_alert_op('Box not found.') unless $box;

    my $configprops = $box->config_props;
    foreach my $propkey (keys %$configprops) {
        next unless $propkey;
        my $postkey = $realform ? "$propkey$pboxid" : $propkey;
        my $propval = LJ::ehtml($postvars->{$postkey});
        my $type    = $configprops->{$propkey}->{type};
        next if $type eq 'hidden';

        my $invalid = 0;
        if ($type eq 'integer') {
            $invalid = 1 if ($propval != int($propval));
            $propval = int($propval);
            my $min = $configprops->{$propkey}->{min};
            my $max = $configprops->{$propkey}->{max};
            $invalid = 1 if ($min && $propval < $min);
            $invalid = 1 if ($max && $propval > $max);
        } else {
            $propval = LJ::ehtml($propval);
        }
        return LJ::Portal->_alert_op('Invalid input') if $invalid;
        unless ($box->set_prop($propkey, $propval)) {
            return LJ::Portal->_alert_op('Error saving configuration');
        }
    }

    my $ops = LJ::Portal->ops_for_box_update($portalconfig, $box);
    push @$ops, { type => 'hide_config_box', pboxid => $pboxid + 0 };
    return $ops;
}

sub delbox_ops {
    my LJ::Portal $self = shift;
    my ($portalconfig, $pboxid) = @_;

    return LJ::Portal->_alert_op('Box not specified.') unless $pboxid;
    my $box = $portalconfig->get_box_by_id($pboxid);
    return LJ::Portal->_alert_op('Box not found.') unless $box;

    my $prevbox = $portalconfig->prev_box($box);
    my $nextbox = $portalconfig->next_box($box);
    $portalconfig->remove_box($pboxid);

    my $ops = [];
    push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $prevbox) } if $prevbox;
    push @$ops, @{ LJ::Portal->ops_for_box_titlebar_update($portalconfig, $nextbox) } if $nextbox;
    # Refresh the add-module menu so unique boxes become re-addable.
    push @$ops, { type => 'update_add_menu' };
    return $ops;
}

sub resetbox_ops {
    my LJ::Portal $self = shift;
    my ($pboxid, $portalconfig) = @_;

    return LJ::Portal->_alert_op('Box not specified.') unless $pboxid;
    my $box = $portalconfig->get_box_by_id($pboxid);
    return LJ::Portal->_alert_op('Box not found.') unless $box;

    $box->set_default_props;

    my $ops = LJ::Portal->ops_for_box_update($portalconfig, $box);
    push @$ops, @{ LJ::Portal->ops_for_config_box_update($box) };
    push @$ops, { type => 'hide_config_box', pboxid => $pboxid + 0 };
    return $ops;
}

# updatebox + resetalldo are inlined in the dispatcher (no method
# indirection in the legacy path), so the ops variant for them lives
# in /portal/index.bml too — see the dispatcher block.

1;
