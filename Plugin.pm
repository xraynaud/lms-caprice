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
use Slim::Utils::Network;

my $log;

# Get the data related to this plugin and preset certain variables with 
# default values in case they are not set
my $prefs = preferences('plugin.caprice');
$prefs->init({ 
    menuLocation => 'radio', 
    orderBy      => 'title', 
    groupByGenre => 1,
    streamType   => 'icecast'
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
    _updateRadiosJson();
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
    
    # On récupère le bon chemin (dans le dossier cache)
    my $filePath = _getJsonFilePath();
    my $menu = [];

    # Fonction de lecture et d'affichage du menu
    my $readAndBuildMenu = sub {
        $log->debug("Lecture du fichier $filePath");

        # Read JSON
        open(my $fh, '<', $filePath) or do {
            $log->error("Cannot open file $filePath : $!");
            $callback->([{ name => "Error: Cannot open file $filePath", type => 'text' }]);
            return;
        };

        local $/;  # Mode "slurp" pour lire tout le fichier
        my $json_content = <$fh>;
        close($fh);

        # Décode le JSON
        my $json;
        eval {
            $json = from_json($json_content);
        };

        if ($@) {
            $log->error("Erreur de parsing JSON : $@");
            $callback->([{ name => "Erreur : Format JSON invalide", type => 'text' }]);
            return;
        }

        # Traite les données comme avant
        if ($prefs->get('groupByGenre')) {
            _parseChannelsWithGroupByGenre($client, _sortChannels($json->{'radios'}), $menu);
        }
        else {
            _parseChannels($client, _sortChannels($json->{'radios'}), $menu);
        }

        $callback->({
            items => $menu
        });
    };

    # On lance la mise à jour et on attend qu'elle se termine avant de lire le fichier
    _updateRadiosJson(0, sub {
        my ($success, $err) = @_;
        
        # Si le téléchargement échoue mais qu'un ancien fichier existe en cache, on le lit quand même
        if (!$success && !-e $filePath) {
            $callback->([{ name => "Erreur réseau : $err", type => 'text' }]);
            return;
        }
        _checkRemoteImageServer(sub {
            $readAndBuildMenu->();
        });
    });
}

sub _getJsonFilePath {
    my $cacheDir = preferences('server')->get('cachedir');
    return File::Spec->catfile($cacheDir, 'radios.json');
}

sub _updateRadiosJson {
    my ($force, $done_cb) = @_;
    my $remote_url = 'https://raw.githubusercontent.com/drocheam/caprice/refs/heads/main/radios.json';
    my $filePath   = _getJsonFilePath();

    # If the file exist already, if force = false, or if the file is less than one week, we do nothing. 
    if (!$force && -e $filePath && (-M $filePath < 7)) {
        $done_cb->(1) if $done_cb;
        return;
    }

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $http    = shift;
            my $content = $http->content;

            my $decoded;
            eval {
                $decoded = from_json($content);
            };

            if ($@ || ref($decoded) ne 'HASH' || !$decoded->{'radios'} || scalar(@{$decoded->{'radios'}}) == 0) {
                $log->error("Échec de la mise à jour de caprice_radios.json : JSON invalide.");
                $done_cb->(0, "Format JSON invalide") if $done_cb;
                return;
            }

            if (open(my $fh, '>:raw', $filePath)) {
                print $fh $content;
                close($fh);
                $done_cb->(1) if $done_cb;
            }
            else {
                $log->error("Impossible d'écrire dans $filePath : $!");
                $done_cb->(0, "Erreur d'écriture disque : $!") if $done_cb;
            }
        },
        sub {
            my ($http, $error) = @_;
            $log->error("Erreur réseau lors du téléchargement de radios.json : $error");
            $done_cb->(0, $error) if $done_cb;
        },
        {
            timeout => 15,
        }
    )->get($remote_url);
}

sub _parseChannels {
    my ($client, $channels, $menu) = @_;
    
    for my $channel (@$channels) {
        push @$menu, _parseChannel($channel);
    }

    if (!$prefs->get('groupByGenre')) {
        push @$menu, {
            name => cstring($client, 'PLUGIN_CAPRICE_BY_GENRE'),
            type => 'menu',
            image => 'html/images/genres.png',
            items => [_parseChannelsWithGroupByGenre($client, $channels)]
        };
    }
}

sub _parseChannelsWithGroupByGenre {
    my ($client, $channels, $menu) = @_;

    my %menu_items;

    # Create submenus for each genre.
    # First check if the genre menu doesn't exist yet. If if doesn't,
    # create the menu item and let `items` reference to a (yet) empty
    # array. Then for each genre, parse the channel and add it to the
    # array. As this works by reference it can all be done in one loop.

    for my $channel (@$channels) {
        for my $genre (_getGenreName($channel->{'style'})) {
            if (!exists($menu_items{$genre})) {
                $menu_items{ $genre } = ();
                push @$menu, {
                    name => ucfirst($genre),
                    items => \@{$menu_items{$genre}}
                };
            }
            push @{ $menu_items{ $genre } }, _parseChannel($channel);
        }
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
    my $img = _getImage($channel);

    $log->warn("Using $img as vignette for channel " . $channel->{'name'});

    return {
        name  => _getFirstLineText($channel, 0),
        genre => _getGenreName($channel->{'style'}),
        line1 => _getFirstLineText($channel, 1),
        type  => 'audio',
        url   => _getStream($channel),
        image => $img,
    };
}

my $USE_REMOTE_IMAGES = 1; # 1 pour autoriser la vérification, 0 pour forcer le fallback
my $REMOTE_SERVER_OK  = 0; # État dynamique du serveur (0 = hors ligne par défaut)
my $LAST_IMAGE_CHECK  = 0; # Timestamp de la dernière vérification
my $IMAGE_BASE_URL    = 'http://radcap.ru/stylegraf';
my $FALLBACK_ICON     = 'https://raw.githubusercontent.com/xraynaud/lms-caprice/main/HTML/EN/plugins/Caprice/html/images/fallback.png';#'/plugins/Caprice/html/images/fallback.png';

sub _checkRemoteImageServer {
    my ($done_cb) = @_;

    if (!$USE_REMOTE_IMAGES || (time() - $LAST_IMAGE_CHECK) < 1800) {
        $REMOTE_SERVER_OK = 0 unless $USE_REMOTE_IMAGES;
        $done_cb->() if $done_cb;
        return;
    }

    $LAST_IMAGE_CHECK = time();
    my $test_url = "$IMAGE_BASE_URL/accordeon-c.jpg";

    Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $http = shift;
            if ($http->code == 200) {
                $log->debug("radcap.ru unavailable.");
                $REMOTE_SERVER_OK = 1;
            }
            else {
                $log->warn("radcap.ru returned code: " . $http->code);
                $REMOTE_SERVER_OK = 0;
            }
            $done_cb->() if $done_cb;
        },
        sub {
            my ($http, $error) = @_;
            $log->warn("radcap.ru unavailable : $error");
            $REMOTE_SERVER_OK = 0;
            $done_cb->() if $done_cb;
        },
        {
            timeout => 5,
        }
    )->head($test_url);
}

sub _getImage {
    my ($channel) = @_;

    # Si le serveur distant est activé ET confirmé en ligne
    if ($USE_REMOTE_IMAGES && $REMOTE_SERVER_OK && $channel->{'image'}) {
        my $img_name = $channel->{'image'};
        
        # Retire "cvr_" au début et les chiffres à la fin (ex: "cvr_accordeon1" -> "accordeon")
        $img_name =~ s/^cvr_//;
        $img_name =~ s/\d+$//;
        
        return "$IMAGE_BASE_URL/${img_name}-c.jpg" if $img_name;
    }
    # Repli vers l'icône par défaut si le serveur distant est hors ligne
    return $FALLBACK_ICON;
}

my %GENRE_MAP = (
    '0'  => 'Blues / Soul / Funk / R&B',
    '1'  => 'Classical',
    '2'  => 'Country Music',
    '3'  => 'Electronic Music',
    '4'  => 'Ethnic / Folk / Spirit Music',
    '5'  => 'Jazz',
    '6'  => 'Metal / Hardcore',
    '7'  => 'Miscellaneous',
    '8'  => 'Pop Music',
    '9'  => 'Hip-hop / Rap Music',
    '10' => 'Reggae / Ska',
    '11' => 'Rock Music',
    '12' => 'Russian Songs',
);

sub _getGenreName {
    my ($style_id) = @_;
    
    return 'Miscellaneous' unless defined $style_id;
    return $GENRE_MAP{$style_id} // "Other ($style_id)";
}

sub _getStream {
    my ($channel) = @_;

    if ($prefs->get('streamType') eq 'shoutcast') {
        return $channel->{'shoutcast'} || $channel->{'url'};
    }
    else {
        return $channel->{'url'} || $channel->{'shoutcast'};
    }
}


sub _sortChannels {
    my ($channels) = shift;

    my @sorted_channels;
    my $orderBy = $prefs->get('orderBy');

    $log->warn("Order by is set to $orderBy");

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
