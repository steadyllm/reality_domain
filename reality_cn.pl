#!/usr/bin/env perl
# Read existing public measurements only. Both callers explicitly opt in.
use strict;
use warnings;
use utf8;
use JSON::PP;
use File::Temp qw(tempfile);
use Time::Local qw(timegm);
use Socket qw(inet_pton AF_INET AF_INET6);

# Output is Unicode text. The :encoding layer needs Encode, absent in perl-base.
binmode STDOUT, ':utf8';
umask 0077;
my $native_list = eval { require MIME::Base64; require Digest::MD5; 1 };
my ($format, $lang, @input) = @ARGV;
die "Usage: perl reality_cn.pl json|table|monitor zh|en domain ...\n"
    unless @input && $format =~ /^(json|table|monitor)$/ && $lang =~ /^(zh|en)$/;
my $en = $lang eq 'en';
my $json = JSON::PP->new->ascii->canonical;
my $limit = 2 * 1024 * 1024;
my $base = 'https://en.greatfire.org/api';
my $failures = 0;
my $subscription = 'https://raw.githubusercontent.com/gfwlist/gfwlist/master/gfwlist.txt';
my $cache = $ENV{CN_CACHE_DIR} // (defined $ENV{HOME} ? "$ENV{HOME}/.reality-cn-cache" : '');
$cache = '' unless eval { require Digest::SHA; 1 };
if (length $cache) {
    mkdir $cache, 0700 unless -e $cache;
    my @s = lstat $cache;
    $cache = '' unless @s && -d _ && $s[4] == $> && !($s[2] & 0077);
}

# Cache only parsed, structurally valid replies. Never execute remote rules.
sub fetch {
    my ($url, $parse) = @_;
    my $path = $cache ? "$cache/" . Digest::SHA::sha256_hex($url) : '';
    if ($cache && -f $path && !-l $path) {
        my @s = stat $path;
        if (@s && $s[7] <= $limit && time >= $s[9] && time - $s[9] < 21600
            && open(my $fh, '<', $path)) {
            local $/;
            my $value = eval { $parse->(scalar <$fh>) };
            return $value if defined $value;
        }
    }
    # Do not keep waiting on an unreachable API for an entire list of domains.
    my $api = index($url, "$base/") == 0;
    return if $api && $failures >= 3;
    open my $http, '-|', 'curl', '-qfsS', '--proto', '=https', '--connect-timeout', '3',
        '--max-time', '6', '--max-filesize', $limit, $url or return;
    my $raw = '';
    while (length($raw) <= $limit) {
        my $n = read $http, my $chunk, 16384;
        return unless defined $n;
        last unless $n;
        $raw .= $chunk;
    }
    if (!close($http) || !length($raw) || length($raw) > $limit) {
        ++$failures if $api;
        return;
    }
    $failures = 0 if $api;
    my $value = eval { $parse->($raw) };
    return unless defined $value;
    if ($cache) {
        eval {
            my ($fh, $tmp) = tempfile('download-XXXXXXXX', DIR => $cache, UNLINK => 1);
            print {$fh} $raw or die;
            close $fh or die;
            rename $tmp, $path or die;
        };
    }
    return $value;
}

# On minimal Linux, coreutils can decode and verify the subscription instead.
# Pass bounded input by private file, never as shell text or command arguments.
sub filter_bytes {
    my ($input, @command) = @_;
    my $file = File::Temp->new(TMPDIR => 1);
    print {$file} $input or die;
    close $file or die;
    push @command, '-i' if $^O eq 'darwin' && $command[0] eq 'base64';
    open my $pipe, '-|', @command, $file->filename or die;
    local $/;
    my $output = <$pipe>;
    close $pipe or die;
    return $output;
}

sub list_checksum {
    my ($data) = @_;
    return Digest::MD5::md5_base64($data) if $native_list;
    my ($hex) = filter_bytes($data, 'md5sum') =~ /\A([a-f0-9]{32})\s/ or die;
    my $sum = filter_bytes(pack('H*', $hex), 'base64');
    $sum =~ s/==\s*\z//;
    return $sum;
}

# Restrict matching to host rules and literal HTTPS roots. No downloaded regex.
sub parse_list {
    my ($raw) = @_;
    return unless $raw =~ m{\A[A-Za-z0-9+/=\s]+\z};
    $raw =~ s/\s+//g;
    my $decoded = $native_list ? MIME::Base64::decode_base64($raw) : filter_bytes($raw, 'base64', '-d');
    my @lines = grep { length } split /\r?\n/, $decoded;
    return unless @lines && $lines[0] =~ /^\[AutoProxy [\d.]+\]$/;
    my ($sum) = map { /^! Checksum:\s*([\w+\/]+)$/ ? $1 : () } @lines;
    return unless $sum && $sum eq list_checksum(join("\n", grep { !/^! Checksum:/ } @lines) . "\n");
    my %rules;
    for my $line (@lines) {
        my $allow = $line =~ s/^\@\@//;
        my ($type, $host);
        if ($line =~ m{^\|\|(\*\.)?([a-z0-9.-]+)(?:\^|/)?$}i) {
            ($type, $host) = ($1 ? 'sub' : 'suffix', lc $2);
        } elsif ($line =~ m{^\|https://([a-z0-9.-]+)/?\|?$}i) {
            ($type, $host) = ('exact', lc $1);
        } else { next }
        $rules{$allow ? 'except' : 'listed'}{$type}{$host} = 1;
    }
    return $rules{listed} ? \%rules : undef;
}

sub list_status {
    my ($rules, $host) = @_;
    return 'unavailable' unless $rules;
    for my $action (qw(except listed)) {
        my $set = $rules->{$action} or next;
        return $action if $set->{exact}{$host};
        my $suffix = $host;
        do {
            return $action if $set->{suffix}{$suffix} || ($host ne $suffix && $set->{sub}{$suffix});
        } while ($suffix =~ s/^[^.]+\.//);
    }
    return 'no_match';
}

sub iso_time {
    my ($s) = @_;
    return unless defined $s && $s =~ /\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?Z\z/;
    return scalar eval { timegm($6, $5, $4, $3, $2-1, $1) };
}

# GreatFire's numeric detector verdicts are per test, not the 90-day headline.
# Only infer a possible SNI issue from comparable HTTPS rows, never from a list.
sub classify {
    my ($out, $detail) = @_;
    my %verdict;
    for my $c (@{$detail->{explain}{classes}}) {
        next unless ref $c eq 'HASH' && defined $c->{cls};
        $verdict{$c->{cls}} = $c->{verdict} // 1;
    }
    my $dns = $verdict{DNSPoisoning} // 1;
    my $reset = $verdict{ConnectionReset} // 1;
    $out->{dns} = $dns eq '5' ? 'poisoned' : $dns eq '2' ? 'not_observed' : 'unknown';
    $out->{https_reset} = $reset eq '5' ? 'observed' : $reset eq '2' ? 'not_observed' : 'unknown';
    return unless $dns eq '2';
    my @rows = grep { ref $_ eq 'HASH' } @{$detail->{rows}};
    # Country IDs in GreatFire's test API: 8 = US control, 10 = mainland CN.
    my @direct = grep { ($_->{num_redirects} // '') eq '0' } @rows;
    my %control;
    for my $r (@direct) {
        next unless ($r->{location_country_id} // '') eq '8' && ($r->{curl_exit_value} // '') eq '0'
            && ($r->{http_code} // '') =~ /^2\d\d$/;
        my $ip = $r->{host_ip} // '';
        $control{$ip} = 1 if inet_pton(AF_INET, $ip) || inet_pton(AF_INET6, $ip);
    }
    my @cn = grep { ($_->{location_country_id} // '') eq '10' } @rows;
    if (grep { $_->{invalid_dns_server_dig_host_ip} } @cn) {
        $out->{dns} = 'unknown';
        return;
    }
    my @failed = grep {
        my $code = $_->{curl_exit_value} // -1;
        ($_->{num_redirects} // '') eq '0' && $control{$_->{host_ip} // ''}
            && ($_->{http_code} // '') eq '0' && ($code eq '35' || ($code eq '56' && $reset eq '5'))
    } @cn;
    # An HTTPS receive error (56) alone does not establish a handshake failure.
    if (@cn >= 2 && @failed == @cn && $out->{greatfire} eq 'blocked'
        && grep { $_->{curl_exit_value} eq '35' } @failed) {
        $out->{sni} = 'suspected';
    } elsif ($out->{greatfire} eq 'reachable' && $reset eq '2'
             && grep { ($_->{curl_exit_value} // '') eq '0' && ($_->{http_code} // '') =~ /^[23]\d\d$/ } @cn) {
        $out->{sni} = 'not_observed';
    }
}

sub measurement {
    my ($out) = @_;
    my $host = $out->{domain};
    my $report = fetch("$base/verdict?path=https/$host", sub {
        my $r = decode_json($_[0]);
        return unless ref $r eq 'HASH' && ($r->{url} // '') =~ m{^https://\Q$host\E/?$}i
            && JSON::PP::is_bool($r->{found}) && ref $r->{history} eq 'ARRAY';
        return $r;
    });
    return unless $report;
    $out->{greatfire} = 'unknown';
    return unless $report->{found};
    my %labels = ('not blocked' => 'reachable', blocked => 'blocked',
                  redirected => 'redirected', contradictory => 'intermittent', intermittent => 'intermittent');
    my @tests = grep { ref $_ eq 'HASH' && defined $labels{$_->{label} // ''}
        && ($_->{id} // '') =~ /^\d{1,15}$/ && defined iso_time($_->{created}) } @{$report->{history}};
    my ($test) = sort { iso_time($b->{created}) <=> iso_time($a->{created}) } @tests;
    return unless $test;
    my $age = time - iso_time($test->{created});
    return if $age < -300;
    $out->{measured_at} = $test->{created};
    $out->{test_id} = 0 + $test->{id};
    if ($report->{stale} || $age > 90 * 86400) {
        $out->{greatfire} = 'stale';
        return;
    }
    $out->{greatfire} = $labels{$test->{label}};
    my $detail = fetch("$base/test?id=$test->{id}", sub {
        my $d = decode_json($_[0]);
        return unless ref $d eq 'HASH' && ($d->{id} // '') eq $test->{id}
            && ref $d->{explain} eq 'HASH' && ref $d->{explain}{classes} eq 'ARRAY'
            && ref $d->{rows} eq 'ARRAY';
        return $d;
    });
    classify($out, $detail) if $detail;
}

my %zh = (
    reachable => '可达', blocked => '受阻', redirected => '被重定向', intermittent => '间歇异常',
    stale => '记录过期', unknown => '证据不足', unavailable => '来源不可用', not_observed => '未观察到',
    poisoned => '疑似污染', observed => '有重置', suspected => '疑似封锁',
    listed => '命中', except => '例外', no_match => '未命中', skipped => '跳过',
);
sub label { return $en ? $_[0] : $zh{$_[0]} }
my ($rules, %seen, @results);
for my $name (@input) {
    my $host = lc $name;
    $host =~ s/\.$//;
    next if $seen{$host}++;
    my $out = {domain => $host, gfwlist => 'skipped', greatfire => 'skipped',
               dns => 'unknown', sni => 'unknown', https_reset => 'unknown', measured_at => undef, test_id => undef};
    if (length($host) <= 253 && $host =~ /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/
        && $host !~ /\.(?:local|internal|localhost|invalid|test|onion|arpa)$/) {
        $rules //= fetch($subscription, \&parse_list) // 0;
        $out->{gfwlist} = list_status($rules, $host);
        $out->{greatfire} = 'unavailable';
        measurement($out);
    }
    push @results, $out;
}
if ($format eq 'json') {
    print $json->encode(\@results), "\n";
    exit 0;
}
for my $r (@results) {
    my ($gf, $list, $dns, $sni, $rst) = map { label($r->{$_}) } qw(greatfire gfwlist dns sni https_reset);
    my $when = $r->{measured_at} // '-';
    my $line = "$r->{domain}  GreatFire=$gf ($when)  DNS=$dns  SNI=$sni  HTTPS reset=$rst  GFWList=$list";
    if ($format eq 'monitor') {
        my @risk = grep { /^(poisoned|suspected|observed|blocked|redirected|intermittent)$/ }
            @$r{qw(dns sni https_reset greatfire)};
        my $state = 'unknown';
        if ($r->{dns} ne 'unknown' || $r->{https_reset} ne 'unknown') {
            $state = join(',', @risk) if @risk;
            $state = 'reachable' if !@risk && $r->{sni} eq 'not_observed';
        }
        print "$r->{domain}\t$state\t";
    }
    print "$line\n";
}
