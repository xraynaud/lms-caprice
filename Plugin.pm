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

# Get the data related to this plugin and preset certain variables with 
# default values in case they are not set
my $prefs = preferences('plugin.caprice');
$prefs->init({ 
    menuLocation  => 'radio', 
    orderBy       => 'title', 
    groupByGenre  => 1,
    streamQuality => 'hq'
});

# This is the entry point in the script
BEGIN {
    # Initialize the logging
    $log = Slim::Utils::Log->addLogCategory({
        'category'     => 'plugin.caprice',
        'defaultLevel' => 'ERROR',
        'description'  => string('PLUGIN_CAPRICE'),
    });
}

# This is called when squeezebox server loads the plugin.
# It is used to initialize variables and the like.
sub initPlugin {
    my $class = shift;

    # Initialize the plugin with the given values. The 'feed' is the first
    # method called. The available menu entries will be shown in the new 
    # menu entry 'caprice'.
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

# Called when the plugin is stopped
sub shutdownPlugin {
    my $class = shift;
}

# Returns the name to display on the squeezebox
sub getDisplayName { 'PLUGIN_CAPRICE' }

sub playerMenu { undef }

sub _feedHandler {
    my ($client, $callback, $args, $passDict) = @_;

    my $url = 'https://raw.githubusercontent.com/drocheam/caprice/refs/heads/main/radios.json';
    my $menu = [];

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

            if ($prefs->get('groupByGenre')) {
                _parseChannelsWithGroupByGenre($client, _sortChannels($channels), $menu);
            }
            else {
                _parseChannels($client, _sortChannels($channels), $menu);
            }

            $callback->({
                items => $menu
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

    # Create submenus for each genre.
    # First check if the genre menu doesn't exist yet. If it doesn't,
    # create the menu item and let `items` reference to a (yet) empty
    # array. Then for each genre, parse the channel and add it to the
    # array. As this works by reference it can all be done in one loop.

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

    # Sort items within the submenus
    foreach ( @$menu ) {
        $_->{'items'} = _sortChannels($_->{'items'}); 
    }

    # Sort the genres themselves alphabetically
    @$menu = sort { $a->{name} cmp $b->{name} } @$menu;
}

sub _parseChannel {
    my ($channel) = @_;

    return {
        name  => _getFirstLineText($channel, 0),
        genre => _getGenreName($channel->{'style'}),
        line1 => _getFirstLineText($channel, 1),
        type  => 'audio',
        url   => _getStream($channel),
        image => _getImage($channel)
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
    
    # Extrait le nom de la station à la fin de l'URL Icecast (ex: .../abstracthiphop -> abstracthiphop)
    if ($channel->{'url'} && $channel->{'url'} =~ m{/([^/]+)$}) {
        my $slug = $1;
        return "http://radcap.ru/stylegraf/{slug}-c.jpg";
    }

    return 'plugins/Caprice/html/images/icon.png';
}

sub _sortChannels {
    my ($channels) = @_;

    my @sorted_channels;
    my $orderBy = $prefs->get('orderBy');

    if ($orderBy eq 'title') {
        # sort alphabetically but case-insensitive
        @sorted_channels = sort { fc($a->{name}) cmp fc($b->{name}) } @$channels;
    }
    else {
        # do not sort, use order as provided in channel feed
        @sorted_channels = @$channels;
    }

    return \@sorted_channels;
}

sub _getFirstLineText {
    my ($channel, $isFirstLine) = @_;
    return $channel->{'name'};
}

# Always end with a 1 to make Perl happy
1;
