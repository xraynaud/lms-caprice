package Plugins::Caprice::Plugin;

# Plugin to stream audio from Caprice channels
#
# Released under the MIT Licence
# Written by Daniel Vijge
# See file LICENSE for full licence details

use strict;
use utf8;
use vars qw(@ISA);
use base qw(Slim::Plugin::OPMLBased);
use feature qw(fc);

use JSON::XS::VersionOneAndTwo;

use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Utils::PluginManager;
use Slim::Networking::SimpleAsyncHTTP;

my $log;

# Variable globale indiquant si le serveur d'images distant est accessible
my $USE_REMOTE_IMAGES = 0;
my $IMAGE_BASE_URL    = 'http://radcap.ru/stylegraf/';
my $FALLBACK_ICON     = 'html/EN/plugins/Caprice/Caprice_svg.png'; # Icône radio standard de LMS

# Table de correspondance des IDs "style" de radios.json vers des noms de genres
my %GENRE_MAP = (
    '0'  => 'Blues',
    '1'  => 'Classical',
    '2'  => 'Country',
    '3'  => 'Electronic',
    '4'  => 'Ethnic / Folk',
    '5'  => 'Jazz',
    '6'  => 'Metal / Hardcore',
    '7'  => 'Miscellaneous',
    '8'  => 'Pop',
    '9'  => 'Rap / Hip-Hop',
    '10' => 'Reggae / Ska',
    '11' => 'Rock',
    '12' => 'Russian music',
);

my $prefs = preferences('plugin.caprice');
$prefs->init({ 
    menuLocation  => 'radio', 
    orderBy       => 'title', 
    groupByGenre  => 1,
    streamQuality => 'hq'
});

BEGIN {
    $log = Slim::Utils::Log->addLogCategory({
        'category'     => 'plugin.caprice',
        'defaultLevel' => 'ERROR',
        'description'  => string('PLUGIN_CAPRICE'),
    });
}

sub initPlugin {
    my $class = shift;

    $class->SUPER::initPlugin(
        feed   => \&_feedHandler,
        tag    => 'caprice',
        menu   => 'radios',
        is_app => $class->can('nonSNApps') && ($prefs->get('menuLocation') eq 'apps') ? 1 : undef,
        weight => 10,
    );

    if (!$::noweb) {
        require Plugins::Caprice::Settings;
        Plugins::Caprice::Settings->new;
    }
}

sub shutdownPlugin {
    my $class = shift;
}

sub getDisplayName { 'PLUGIN_CAPRICE' }

sub playerMenu { undef }

sub _feedHandler {
    my ($client, $callback, $args, $passDict) = @_;

    my $url = 'https://raw.githubusercontent.com/drocheam/caprice/refs/heads/main/radios.json';

    $log->debug("Téléchargement de $url");

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $http = shift;
            my $json_content = $http->content;

            my $json;
            eval {
                $json = from_json($json_content);
            };

            if ($@ || !$json->{'radios'}) {
                $log->error("Erreur de parsing JSON : $@");
                $callback->([{ name => "Erreur : Format JSON invalide", type => 'text' }]);
                return;
            }

            my $channels = $json->{'radios'};

            # Vérifie si le serveur d'images répond avant de construire le menu
            _checkImageServer(sub {
                my $menu = [];
                if ($prefs->get('groupByGenre')) {
                    _parseChannelsWithGroupByGenre($client, _sortChannels($channels), $menu);
                }
                else {
                    _parseChannels($client, _sortChannels($channels), $menu);
                }

                $callback->({
                    items => $menu
                });
            });
        },
        sub {
            my ($http, $error) = @_;
            $log->error("Erreur lors de la récupération de $url : $error");
            $callback->([{ name => "Erreur réseau : $error", type => 'text' }]);
        },
        {
            cache => 1,
        }
    )->get($url);
}

sub _checkImageServer {
    my ($done_cb) = @_;
    my $test_url = "$IMAGE_BASE_URL/acidjazz-c.jpg";

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $http = shift;
            my $content_type = $http->headers->content_type || '';
            # Vérifie que la réponse est bien une image (et non la page d'erreur HTML de Beget)
            if ($http->code == 200 && $content_type =~ m{^image/}) {
                $USE_REMOTE_IMAGES = 1;
            }
            else {
                $USE_REMOTE_IMAGES = 0;
            }
            $done_cb->();
        },
        sub {
            $USE_REMOTE_IMAGES = 0;
            $done_cb->();
        },
        {
            timeout => 3,
            cache   => 1,
        }
    )->head($test_url);
}

sub _parseChannels {
    my ($client, $channels, $menu) = @_;
    
    for my $channel (@$channels) {
        push @$menu, _parseChannel($channel);
    }

    if (!$prefs->get('groupByGenre')) {
        my @genre_menu;
        _parseChannelsWithGroupByGenre($client, $channels, \@genre_menu);
        push @$menu, {
            name  => cstring($client, 'PLUGIN_CAPRICE_BY_GENRE'),
            type  => 'menu',
            image => 'html/images/genres.png',
            items => \@genre_menu
        };
    }
}

sub _parseChannelsWithGroupByGenre {
    my ($client, $channels, $menu) = @_;

    my %menu_items;

    for my $channel (@$channels) {
        my $genre_name = _getGenreName($channel->{'style'});
        
        if (!exists($menu_items{$genre_name})) {
            $menu_items{$genre_name} = [];
            push @$menu, {
                name  => $genre_name,
                items => $menu_items{$genre_name}
            };
        }
        push @{ $menu_items{$genre_name} }, _parseChannel($channel);
    }

    foreach ( @$menu ) {
        $_->{'items'} = _sortChannels($_->{'items'}); 
    }

    @$menu = sort { $a->{name} cmp $b->{name} } @$menu;
}

sub _parseChannel {
    my ($channel) = @_;
    my $img = _getImage($channel);

    return {
        name  => _getFirstLineText($channel, 0),
        genre => _getGenreName($channel->{'style'}),
        line1 => _getFirstLineText($channel, 1),
        type  => 'audio',
        url   => _getStream($channel),
        image => $img,
        icon  => $img
    };
}

sub _getGenreName {
    my ($style_id) = @_;
    return $GENRE_MAP{$style_id} // "Other ($style_id)";
}

sub _getStream {
    my ($channel) = @_;
    
    if ($prefs->get('streamQuality') eq 'hq') {
        return $channel->{'shoutcast'} || $channel->{'url'};
    }
    else {
        return $channel->{'url'} || $channel->{'shoutcast'};
    }
}

sub _getImage {
    my ($channel) = @_;
    
    if ($USE_REMOTE_IMAGES && $channel->{'url'} && $channel->{'url'} =~ m{/([^/]+)$}) {
        my $slug = $1;
        return "$IMAGE_BASE_URL/stylegraf/${slug}-c.jpg";
    }

    return $FALLBACK_ICON;
}

sub _sortChannels {
    my ($channels) = @_;

    my @sorted_channels;
    my $orderBy = $prefs->get('orderBy');

    if ($orderBy eq 'title') {
        @sorted_channels = sort { fc($a->{name}) cmp fc($b->{name}) } @$channels;
    }
    else {
        @sorted_channels = @$channels;
    }

    return \@sorted_channels;
}

sub _getFirstLineText {
    my ($channel, $isFirstLine) = @_;
    return $channel->{'name'};
}

1;
