#!/usr/bin/env perl
# Test helper: seeds the throwaway IMAP servers and counts messages per folder.
# Runs inside the runner image (it already has Mail::IMAPClient).
#
# Usage: imap-tool.pl <command> <host> <port> <user>
#   password is read from the IMAP_PASSWORD env var (test-only convenience).
# Commands: seed-generic | seed-gmail | delta-generic | delta-gmail | counts
use strict;
use warnings;
use utf8;
use Mail::IMAPClient;
use Encode qw(encode decode);
use Encode::IMAPUTF7;
use POSIX qw(strftime);

binmode STDOUT, ':encoding(UTF-8)';

my ( $cmd, $host, $port, $user ) = @ARGV;
die "usage: $0 cmd host port user\n" unless $user;
my $password = $ENV{IMAP_PASSWORD} // die "IMAP_PASSWORD not set\n";

my $imap = Mail::IMAPClient->new(
    Server          => $host,
    Port            => $port,
    # Throwaway self-signed test servers; Mail::IMAPClient takes SSL options
    # as an arrayref passed to IO::Socket::SSL.
    Ssl             => [ SSL_verify_mode => 0 ],
    User            => $user,
    Password        => $password,
    Uid             => 1,
) or die "connect/login $user\@$host failed: $@\n";

sub utf7 { return encode( 'IMAP-UTF-7', shift ) }
sub fromutf7 { return decode( 'IMAP-UTF-7', shift ) }

my $msgseq = 0;
my $run_tag = sprintf '%d.%d', time, $$;

# A deterministic, unique RFC 5322 message. $id lets the Gmail seed put the
# *same* message (same Message-Id) into several folders, like labels do.
sub message {
    my (%a) = @_;
    my $id      = $a{id} // ( 'm' . ++$msgseq . ".$run_tag" );
    my $days    = $a{days_ago} // 1;
    my $date    = strftime( '%a, %d %b %Y %H:%M:%S +0000', gmtime( time - $days * 86400 ) );
    my $subject = $a{subject} // "Test message $id";
    my $hdr_id  = $a{no_message_id} ? '' : "Message-Id: <$id\@mailmigrate.test>\r\n";
    my $body    = $a{body} // "Body of $id\r\n";
    return "From: Sender <sender\@example.test>\r\n"
      . "To: $user\r\n"
      . "Subject: $subject\r\n"
      . "Date: $date\r\n"
      . $hdr_id
      . "MIME-Version: 1.0\r\n"
      . "Content-Type: text/plain; charset=utf-8\r\n\r\n"
      . $body;
}

sub big_message {
    # ~5 MiB base64 attachment: exercises large APPENDs and size stats.
    my $chunk = ( 'QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9wcXJzdHV2' x 1 ) . "\r\n";
    my $att   = $chunk x 80_000;
    return "From: Sender <sender\@example.test>\r\n"
      . "To: $user\r\nSubject: Big attachment\r\n"
      . 'Date: ' . strftime( '%a, %d %b %Y %H:%M:%S +0000', gmtime( time - 3 * 86400 ) ) . "\r\n"
      . "Message-Id: <big.$run_tag\@mailmigrate.test>\r\nMIME-Version: 1.0\r\n"
      . "Content-Type: multipart/mixed; boundary=XYZ\r\n\r\n"
      . "--XYZ\r\nContent-Type: text/plain\r\n\r\nSee attachment.\r\n"
      . "--XYZ\r\nContent-Type: application/octet-stream; name=big.bin\r\n"
      . "Content-Transfer-Encoding: base64\r\n\r\n$att--XYZ--\r\n";
}

sub ensure_folder {
    my $f = shift;
    return if $f eq 'INBOX';
    my $enc = utf7($f);
    $imap->exists($enc) or $imap->create($enc) or die "create $f: " . $imap->LastError . "\n";
    $imap->subscribe($enc);
}

sub put {
    my ( $folder, $msg, $flags, $days_ago ) = @_;
    ensure_folder($folder);
    my $idate = strftime( '%d-%b-%Y %H:%M:%S +0000', gmtime( time - ( $days_ago // 1 ) * 86400 ) );
    $imap->append_string( utf7($folder), $msg, $flags, $idate )
      or die "append to $folder: " . $imap->LastError . "\n";
}

sub put_n {
    my ( $folder, $n, %a ) = @_;
    put( $folder, message( %a, days_ago => $a{days_ago} // 2 ), $a{flags}, $a{days_ago} // 2 ) for 1 .. $n;
}

my %commands = (
    'seed-generic' => sub {
        put_n( 'INBOX',                   100 );
        put( 'INBOX', big_message(), '\\Seen', 3 );
        put_n( 'Sent',                    40, flags => '\\Seen' );
        # Drafts without Message-Id: only copied (and idempotent) thanks to --addheader.
        put_n( 'Drafts',                  3, no_message_id => 1 );
        put_n( 'Archief',                 20 );
        put_n( 'Archief/Offertes 2024',   60, days_ago => 400 );
        put_n( 'Één',                     30 );
        put_n( 'Projecten/Klant A/2025',  25 );
        put_n( 'Junk',                    5 );    # excluded via options.exclude
    },
    'seed-gmail' => sub {
        my $all = '[Gmail]/Alle berichten';
        my $n   = 0;
        # Every message gets an explicit id so it can be "labelled" into several folders.
        my $label = sub {
            my ( $count, $flags, @folders ) = @_;
            for ( 1 .. $count ) {
                my $msg = message( id => 'g' . ++$n . ".$run_tag" );
                put( $_, $msg, $flags ) for @folders;
            }
        };
        $label->( 40, undef,       'INBOX', $all );
        $label->( 10, undef,       'INBOX', 'Facturen', $all );    # INBOX must win (folderfirst)
        $label->( 5,  '\\Flagged', 'INBOX', '[Gmail]/Met ster', $all );
        $label->( 30, undef,       'Facturen', $all );
        $label->( 12, undef,       'zakelijk', $all );    # sorts after "[Gmail]": the localization trap
        $label->( 20, '\\Seen',    '[Gmail]/Verzonden berichten', $all );
        $label->( 15, '\\Seen',    $all );                 # archived, no label
        $label->( 8,  undef,       '[Gmail]/Belangrijk', $all );    # archived "important"
        $label->( 4,  undef,       '[Gmail]/Spam' );        # Gmail keeps spam out of All Mail
        $label->( 3,  undef,       '[Gmail]/Prullenbak' );  # and trash too
    },
    'delta-generic' => sub {
        put_n( 'INBOX',   5, days_ago => 1 );
        put_n( 'Één',     2, days_ago => 1 );
        # Older than delta.maxage_days: a delta run must not pick this up.
        put_n( 'Archief', 1, days_ago => 60 );
    },
    'delta-gmail' => sub {
        my $all = '[Gmail]/Alle berichten';
        for ( 1 .. 3 ) {
            my $msg = message( id => "gd$_.$run_tag" );
            put( $_, $msg ) for 'INBOX', $all;
        }
    },
    'counts' => sub {
        # "folder<TAB>count", folder names decoded to UTF-8, sorted.
        my @lines;
        for my $f ( $imap->folders ) {
            my $status = $imap->status( $f, 'MESSAGES' ) or next;    # skips \Noselect parents
            my ($c) = ( join( ' ', @$status ) =~ /MESSAGES\s+(\d+)/ ) or next;
            push @lines, fromutf7($f) . "\t$c";
        }
        print "$_\n" for sort @lines;
    },
);

my $run = $commands{$cmd} or die "unknown command $cmd\n";
$run->();
$imap->logout;
