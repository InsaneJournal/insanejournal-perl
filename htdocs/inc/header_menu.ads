	<DIV ID="IJ-sitepage-inner">
	
		<div id="IJ-sitepage-header1">
			<div id="IJ-sitepage-header2">
				<div id="IJ-sitepage-header3">
					<div id="IJ-sitepage-header4">
						<div id="header-content">
							<div id="header-nonmenu">
								<div id="IJ-sitepage-userpic">
									<?_code
        									my $remote = LJ::get_remote();
        									my $remuser;
        									if ($remote->{'user'}){
         									    $remuser = $remote->{'user'};
        									}
        									my $u = LJ::load_user($remuser);
										my $ret;
        									if ($remuser) {
         									    if ($u->{'defaultpicid'}) {
          									        my $picid = $u->{'defaultpicid'};
          									        my $userid = $u->{'userid'};
          									        my %pic;
          									        LJ::load_userpics(\%pic, [ $u, $picid ]);
          									        $ret .= "<a href=$LJ::SITEROOT/allpics.bml>";
          									        $ret .= "<img src='$LJ::USERPIC_ROOT/$picid/$userid' width='$pic{$picid}->{'width'}' height='$pic{$picid}->{'height'}' vspace='3' border='0' alt='$user' />";
          									        $ret .= '</a>';
										    }
										}
										return $ret;
									_code?>
								</div>
								<div id="IJ-sitepage-tweak">
									<div id="IJ-sitepage-tweak-inner">
										<div id="tweak-pic">
											<a href="<?siteroot?>">
											    <img src="<?imgprefix?>/dot.gif" alt="Tweak" border="0" height="100" width="101">
											</a>
										</div>
										<div id="journal-title">
											<h1>
											<a href="<?siteroot?>">
											 InsaneJournal
											 </a>
											</h1>
										</div>
									
										<div id="tweak-says">
                                                       		                 	<p><?_code LJ::tweak_says() _code?></p>
										</div>
									</div>
								</div> <!--end logo -->

							        <div id="IJ-top-ad">
                                                                <?_code
                                                                    my $u = LJ::load_user($remuser);
                                                                    my $u_cap_ads = LJ::get_cap($u, 'no_ads');
                                                                    my $ret;
                                                                    $ret .= '<script type="text/javascript"><!--' . "\n";
                                                                    $ret .= 'google_ad_client = "pub-4149055414517103";' . "\n";
                                                                    $ret .= '/* Site Scheme Top */' . "\n";
                                                                    $ret .= 'google_ad_slot = "1269003262";' . "\n";
                                                                    $ret .= 'google_ad_width = 468;' . "\n";
                                                                    $ret .= 'google_ad_height = 60;' . "\n";
                                                                    $ret .= '//-->' . "\n";
                                                                    $ret .= '</script>' . "\n";
                                                                    $ret .= '<script type="text/javascript"' . "\n";
                                                                    $ret .= 'src="https://pagead2.googlesyndication.com/pagead/show_ads.js">' . "\n";
                                                                    $ret .= '</script>' . "\n";
                                                                    return $ret if (! $u_cap_ads);
                                                                _code?>
                                                                </div>
	
								<div id="IJ-sitepage-login">
									<?_code
        									my $remote = LJ::get_remote();
        									my $remuser;
        									if ($remote->{'user'}){
        									    $remuser = $remote->{'user'};
        									}
        									my $u = LJ::load_user($remuser);
										my $ret;
        									if ($remuser) {
                                                                        	    $ret .= "<form action=\"$LJ::SITEROOT/logout.bml\" method=\"post\">\n";
                                                                        	    $ret .= "<input name=\"user\" value=\"$remuser\" type=\"hidden\">\n";
                                                                        	    $ret .= "<input name=\"sessid\" value=\"$remote->{'_session'}->{'sessid'}\" type=\"hidden\">\n";
										    $ret .= LJ::ljuser($remuser);
                                                                        	    $ret .= "<br>\n";
                                                                        	    $ret .= "<input value=\"Log out?\" type=\"submit\">\n";
                                                                        	    $ret .= "</form>\n";
										} else {
										    $ret .= "<form action=\"$LJ::SITEROOT/login.bml\" method=\"post\">\n";
										    $ret .= "<input type=\"hidden\" name=\"mode\" value=\"login\">\n";
										    $ret .= "<?_ml Username _ml?>:&nbsp;<input type=\"text\" name=\"user\" size=\"15\" class=\"login\">\n";
										    $ret .= "<br>\n";
										    $ret .= "<?_ml Password _ml?>:&nbsp;<input type=\"password\" name=\"password\" size=\"10\" class=\"login\">\n";
										    $ret .= "&nbsp;&nbsp;<input type=image src=\"$LJ::SITEROOT/img/insane/login_but.gif\" width=\"48\" height=\"15\" border=\"0\" align=\"center\">\n";
                                                                                    $ret .= "<br><input type=\"checkbox\" name=\"remember_me\" value=\"1\" />Remember Me</td>\n";
										    $ret .= "</form>\n";
										}
										return $ret;
									_code?>
								</div>
								<div id="IE-clear"></div>	
							</div> <!-- end nonmenu -->
							
							<div id="IJ-sitepage-freqlinks">
								<ul id="freqlinks"> 
									<?_code
									        my $remote = LJ::get_remote();
									        my $remuser;
									        if ($remote->{'user'}){
									         $remuser = $remote->{'user'};
									        }
									        my $u = LJ::load_user($remuser);
       									 	my $uri = BML::get_uri();
										my $ret;
									        if ($remuser) {
                                                                        	    $ret .= "<li><a href=\"$LJ::SITEROOT/portal/index.bml\">My IJ</a></li>\n";
	                                                                            $ret .= "<li><a href=\"$LJ::SITEROOT/update.bml\">$ML{'link.update'}</a></li>\n";
	                                                                            $ret .= "<li><a href=\"$LJ::SITEROOT/users/$remuser/friends\">$ML{'link.friends'}</a></li>\n";
	                                                                            $ret .= "<li><a href=\"$LJ::SITEROOT/site/\">Site Map</a></li>\n";
										} else {
										    $ret .= "<li><a href=\"$LJ::SITEROOT/create.bml\">Create Account</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/login.bml\">IJ Login</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/openid/\">OpenID Login</a></li>\n";
										}
										return $ret;
									_code?>
								</ul>
									<div id="top-search">
										<?_code
										    my $ret;
										    $ret .= "<form action=\"$LJ::SITEROOT/multisearch.bml\">";
										    my ($cur, $val) = ("user", "");
										    my ($uri, $args) = (BML::get_uri(), BML::get_query_string());
										    if ($uri eq "$LJ::SITEROOT/interests.bml" && $args =~ /int=(.+?)(&|$)/) {
										        $cur = "int";
										        $val = LJ::durl($1);
										    }
										    if ($FORM{'s_loc'}) {
										        $cur = "region";
										    }
										    my $hval = LJ::ehtml($val);
										    $ret .= "<input id='searchlj' type='text' name='q' size='15' class='login' value='$hval'> ";
										    $ret .= "<span id='searchby'>" . BML::ml("honeycomb.searchby") . " </span>";
										    $ret .= ":&nbsp;\n";
										    $ret .= '<select name=type>';
										    foreach my $it (
										                    ["user", BML::ml("Username")],
										                    ["email", BML::ml("Email")],
										                    ["region", BML::ml("honeycomb.search.region")],
										                    ["int", BML::ml("honeycomb.search.int")],
										                    ["aolim", BML::ml("honeycomb.search.aolim")],
										                    ["icq", BML::ml("honeycomb.search.icq")],
										                    ["yahoo", BML::ml("honeycomb.search.yahoo")],
										                    ["msn", BML::ml("honeycomb.search.msn")],
										                    ["jabber", BML::ml("honeycomb.search.jabber")],
										                   ) {
										        next if ($it->[0] eq "region" && $LJ::DISABLED{'directory'});
										        $ret .= "<option value=$it->[0]$sel>$it->[1]\n";
										    }
										    $ret .= "</select><img src=\"<?imgprefix?>/dot.gif\" width=\"1\" height=\"5\" alt=\"\">\n";
										    $ret .= "<input type=submit value=\"<?_ml btn.search _ml?>\" id=\"searchsub\">\n";
										    $ret .= "</form>";
										    return $ret;
										_code?>
									</div>
							</div><!-- end frequently used links-->
							
						</div> <!-- end header content -->
						
					</div><!-- end header4 -->
				</div><!-- end header3 -->
			</div><!-- end header2 -->
		</div> <!-- end header1 -->
		
		<div id="IJ-sitepage-body">
			<div id="IJ-sitepage-body-inner">
		
				<div id="IJ-sitepage-columns">
					<div id="IJ-sitepage-columns-inner">
				
						<div id="IJ-sitepage-nav"> 
							<div id="IJ-sitepage-nav-inner">
								<ul id="nav"> 
									<li class="nav-header"><span class=" notlink">View</span>
									<?_code
										my $remote = LJ::get_remote();
										my $remuser;
										if ($remote->{'user'}){
										    $remuser = $remote->{'user'};
										}
										my $ret;
										if ($remuser) {	
										    my $u = LJ::load_user($remuser);
										    my $message_count = $u->new_message_count;

										    $ret .= "<ul>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/users/$remuser\">$ML{'link.recent'}</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/userinfo.bml\">$ML{'link.userinfo'}</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/users/$remuser/friends\">$ML{'link.friends'}</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/users/$remuser/calendar\">My Archive</a></li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/tools/memories.bml\">$ML{'link.memories'}</a></li>\n";
                                                                                    $ret .= "<li><a href=\"$LJ::SITEROOT/inbox/\">Notifications ($message_count)</a> </li>\n";
										    $ret .= "<li><a href=\"$LJ::SITEROOT/privatemessages.bml\">$ML{'link.privatemessages'}</a></li>\n";
										    $ret .= "</ul>\n";
										} else {
										    $ret .= "<ul>\n";
                                                                                    $ret .= "<li><a href=\"$LJ::SITEROOT/create.bml\">Create Account</a></li>\n";
                                                                                    $ret .= "<li><a href=\"$LJ::SITEROOT/login.bml\">IJ Login</a></li>\n";
                                                                                    $ret .= "<li><a href=\"$LJ::SITEROOT/openid/\">OpenID Login</a></li>\n";
										    $ret .= "</ul>\n";
										}
										return $ret;
									_code?>
									</li>
									<li class="nav-header"><span class="notlink">Journal</span>
										<ul>
										<li><a href="<?siteroot?>/update.bml">Post</a></li>
										<li><a href="<?siteroot?>/editjournal.bml">Edit Entries</a></li>
										<li><a href="<?siteroot?>/customize/">Customize Journal</a></li>
										<li><a href="<?siteroot?>/manage/comments/">Comment Settings</a></li> 
										<li><a href="<?siteroot?>/tools/recent_comments.bml">Recent Comments</a></li>
										<li><a href="<?siteroot?>/manage/tags.bml">Manage Tags</a></li>
										</ul>
									</li>
									<li class="nav-header"><span class="notlink">Account</span>
										<ul>
										<li><a href="<?siteroot?>/manage/">Manage Account</a></li>
										<li><a href="<?siteroot?>/manage/settings/">Viewing Options</a></li> 
										<li><a href="<?siteroot?>/manage/profile/">Manage Profile</a></li>
                                                                                <li><a href="<?siteroot?>/manage/subscriptions/">Manage Notifications</a></li>
										<li><a href="<?siteroot?>/editpics.bml">Manage Pictures</a></li>
										<li><a href="<?siteroot?>/schools/manage.bml">Manage Schools</a></li>
										<li><a href="<?siteroot?>/accountstatus.bml">Account Status</a></li>
										</ul>
									</li>
									<li class="nav-header"><span class="notlink">Friends</span>
										<ul>
										<li><a href="<?siteroot?>/friends/edit.bml">Edit Friends</a></li>
										<li><a href="<?siteroot?>/friends/editgroups.bml">Edit Custom Groups</a></li>
										<li><a href="<?siteroot?>/friends/filter.bml">Friends Filter</a></li>
										<li><a href="<?siteroot?>/friends/nudge.bml">Nudge Friends</a></li>
										<li><a href="<?siteroot?>/friends/invite.bml">Invite</a></li>
										<li><a href="<?siteroot?>/syn/">Create RSS Feed</a></li>
										</ul>
									</li>
									<li class="nav-header"><span class="notlink">Asylums</span>
										<ul>
										<li><a href="<?siteroot?>/update.bml">Post</a></li>
										<li><a href="<?siteroot?>/manage/invites.bml">Asylum Invitations</a></li>
										<li><a href="<?siteroot?>/asylum/manage.bml">Manage Asylums</a></li>
										<li><a href="<?siteroot?>/asylum/create.bml">Create Asylum</a></li>
										</ul>
									</li>
									<li class="nav-header"><span class="notlink">Site</span>
										<ul>
										<li><a href="<?siteroot?>/support/">Support</a></li>
										<li><a href="<?siteroot?>/pay/">Upgrade Account</a></li>
											<li><a href="<?siteroot?>/pay/items.bml">My Items</a></li>
										<li><a href="<?siteroot?>/support/faq.bml">FAQs</a></li>
										<li><a href="<?siteroot?>/directory.bml">Search By Location</a></li>
										<li><a href="<?siteroot?>/interests.bml">Search By Interest</a></li>
										<li><a href="<?siteroot?>/random.bml">Search Randomly</a></li>
										</ul>
									</li>
								</ul>						
							</div><!-- end nav-inner -->
						</div> <!--end sitepage nav-->	
					
						
						<div id="IJ-sitepage-content">
							<div id="IJ-sitepage-content-inner">
							
								<div id="ad-banner">
									<?_code
									     require '/home/lj/cgi-bin/ljlib.pl';
									     $remote = LJ::get_remote();
									      if ($remote) {
									       $cap_ads = LJ::get_cap($remote, 'no_ads');
									      }
									      my $retgoogle;
									      $retgoogle .= "\n<center>\n";
									      $retgoogle .= "<script language='JavaScript'>\n";
									      $retgoogle .= "<!--\n";
									      $retgoogle .= "google_ad_client = 'pub-4149055414517103'\;\n";
									      $retgoogle .= "google_ad_width = 728\;\n";
									      $retgoogle .= "google_ad_height = 90\;\n";
									      $retgoogle .= "google_ad_format = \"728x90_as\"\;\n";
									      $retgoogle .= "google_ad_type = \"text\"\;\n";
									      $retgoogle .= "google_ad_channel = \"8763189489\"\;\n";
									      $retgoogle .= "google_color_border = \"EAEAEA\"\;\n";
									      $retgoogle .= "google_color_bg = \"FFFFFF\"\;\n";
									      $retgoogle .= "google_color_link = \"000000\"\;\n";
									      $retgoogle .= "google_color_url = \"DDDDDD\"\;\n";
									      $retgoogle .= "google_color_text = \"000000\"\;\n";
									      $retgoogle .= "google_alternate_ad_url = \"https://www.insanejournal.com/stc/script.html\";\n";
									      $retgoogle .= "// -->\n";
									      $retgoogle .= "</script>\n";
									      $retgoogle .= "<script language='JavaScript'\n";
									      $retgoogle .= "src='https://pagead2.googlesyndication.com/pagead/show_ads.js'>\n";
									      $retgoogle .= "</script></center>\n";
									
									      my $retcpx;
                                                                              $retcpx .= "\n<center>\n"; 
									      $retcpx .= "<!-- BEGIN STANDARD TAG - 728 x 90 - insanejournal.com: Run-of-site - DO NOT MODIFY -->\n";
									      $retcpx .= "<IFRAME FRAMEBORDER=0 MARGINWIDTH=0 MARGINHEIGHT=0 SCROLLING=NO WIDTH=728 HEIGHT=90 SRC=\"https://adserving.cpxinteractive.com/st?ad_type=iframe&ad_size=728x90&section=307482\"></IFRAME>\n";
									      $retcpx .= "<!-- END TAG -->\n";
                                                                              $retcpx .= "</center>\n"; 

                                                                              my $rettribal;
                                                                              $rettribal .= "<script type=\"text/javascript\"><!--\n";
                                                                              $rettribal .= "e9 = new Object();\n";
                                                                              $rettribal .= "e9.size = \"728x90\";\n";
                                                                              #$rettribal .= "e9.noAd = 1;\n";
                                                                              $rettribal .= "//--></script>\n";
                                                                              $rettribal .= "<script type=\"text/javascript\" src=\"https://tags.expo9.exponential.com/tags/InsaneJournal/ROS/tags.js\"></script>\n";

                                                                              if ( ! $cap_ads) {
                                                                   	      #    if ( int(rand(3)) != 0) {
                                                                              #         return $rettribal;
                                                                              #    } else {
                                                                              #         return $retcpx;
                                                                              #    }
                                                                              }
									  _code?>
								</div>
								
								<div id="ljbreadcrumbs">
									<?breadcrumbs?>
								</div>
													
									<?_code
									     require '/home/lj/cgi-bin/ljlib.pl';
									     $remote = LJ::get_remote();
									     my $uri = BML::get_uri();
									      if ($remote) {
									       $cap_ads = LJ::get_cap($remote, 'no_ads');
									      }
									      my $retgoogle;
									      $retgoogle .= "<div id=\"ad-stack\">\n";
									      $retgoogle .= "<script language='JavaScript'>\n";
									      $retgoogle .= "<!--\n";
									      $retgoogle .= "google_ad_client = 'pub-4149055414517103'\;\n";
									      $retgoogle .= "//Ad-Stack\n";
									      $retgoogle .= "google_ad_slot = \"7011721656\";\n";
									      $retgoogle .= "google_ad_width = 120\;\n";
									      $retgoogle .= "google_ad_height = 600\;\n";
									      $retgoogle .= "// -->\n";
									      $retgoogle .= "</script>\n";
									      $retgoogle .= "<script language='JavaScript'\n";
									      $retgoogle .= "src='https://pagead2.googlesyndication.com/pagead/show_ads.js'>\n";
									      $retgoogle .= "</script>\n";
									      $retgoogle .= "</div>\n";									
                                                                              my $retcpx;
                                                                              $retcpx .= "<div id=\"ad-stack\">\n";
                                                                              $retcpx .= "<!-- BEGIN STANDARD TAG - 120 x 600 - insanejournal.com: Run-of-site - DO NOT MODIFY -->\n";
                                                                              $retcpx .= "<SCRIPT TYPE=\"text/javascript\" SRC=\"https://adserving.cpxinteractive.com/st?ad_type=ad&ad_size=120x600&section=307482\"></SCRIPT>\n";
                                                                              $retcpx .= "<!-- END TAG -->\n";
                                                                              $retcpx .= "</div>\n";

                                                                              my $rettribal;
                                                                              $rettribal .= "<div id=\"ad-stack\">\n";
                                                                              $rettribal .= "<script type=\"text/javascript\"><!--\n";
                                                                              $rettribal .= "e9 = new Object();\n";
                                                                              $rettribal .= "e9.size = \"120x600\";\n";
                                                                              #$rettribal .= "e9.noAd = 1;\n";
                                                                              $rettribal .= "//--></script>\n";
                                                                              $rettribal .= "<script type=\"text/javascript\" src=\"https://tags.expo9.exponential.com/tags/InsaneJournal/ROS/tags.js\"></script>\n";
                                                                              $rettribal .= "</div>\n";


									      if ( ! $cap_ads && ! ($uri =~ "/manage/" || $uri =~ "/customize/" || $uri =~ "/support/" || $uri =~ "/portal/")) {
                                                                                  #if ( int(rand(3)) != 0) {
                                                                                  #     return $retgoogle;
                                                                                  #} else {
                                                                                  #     return $rettribal;
                                                                                  #}
									      }
									_code?>
	
