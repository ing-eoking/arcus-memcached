#!/usr/bin/perl

use strict;
use Test::More tests => 35;
use FindBin qw($Bin);
use lib "$Bin/lib";
use MemcachedTest;

use constant ENTRY_EXISTS     => 0;
use constant ENTRY_MISSING    => 1;


my $engine = shift;
my $server = get_memcached($engine);
my $sock = $server->sock;
my $cmd;
my $val;
my $rst;

# set foo (and should get it)
$cmd = "set foo 0 0 6"; $val = "fooval"; $rst = "STORED";
mem_cmd_is($sock, $cmd, $val, $rst);
$cmd = "get foo";
$rst = "VALUE foo 0 6
fooval
END";
mem_cmd_is($sock, $cmd, "", $rst);

my $usock = $server->new_udp_sock
    or die "Can't bind : $@\n";

# testing sequence of request ids
for my $offt (1, 1, 2) {
    my $req = 160 + $offt;
    my $res = send_udp_request($usock, $req, "get foo\r\n");
    ok($res, "got result");
    is(keys %$res, 1, "one key (one packet)");
    ok($res->{0}, "only got seq number 0");
    is(substr($res->{0}, 8), "VALUE foo 0 6\r\nfooval\r\nEND\r\n");
    is(hexify(substr($res->{0}, 0, 2)), hexify(pack("n", $req)), "udp request number in response ($req) is correct");
}

# op tests
udp_set_test(45,"aval0","1",0,0);
udp_set_test(45,"bval0","abcd" x 1024,0,0);
udp_get_test(45,"aval0","1",::ENTRY_EXISTS);
udp_get_test(45,"4040","1",::ENTRY_MISSING);
udp_get_test(45,"bval0","abcd" x 1024,::ENTRY_EXISTS);
udp_incr_decr_test(45,"aval0","1","incr",1);
udp_incr_decr_test(45,"aval0","1","decr",2);
udp_delete_test(45,"aval0");

# after test
release_memcached($engine, $server);

sub udp_set_test {
    my ($req_id, $key, $value, $flags, $exp) = @_;
    my $val_len = length($value);
    my $req = "set $key $flags $exp $val_len\r\n$value\r\n";

    my $datagrams = send_udp_request($usock, $req_id, $req);
    my $resp = construct_udp_message($datagrams);

    is($resp,"STORED\r\n","Store key $key using ASCII protocol");
}

sub udp_get_test {
    my ($req_id, $key, $value, $exists) = @_;
    my $value_len = length($value);
    my $req = "get $key\r\n";

    my $datagrams = send_udp_request($usock, $req_id, $req);
    my $resp = construct_udp_message($datagrams);

    if ($exists == ::ENTRY_EXISTS) {
        is($resp,"VALUE $key 0 $value_len\r\n$value\r\nEND\r\n","Retrieve entry with key $key using ASCII protocol");
    } else {
        is($resp,"END\r\n","Retrieve non existing entry with key $key using ASCII protocol");
    }
}

sub udp_delete_test {
    my ($req_id, $key) = @_;
    my $req = "delete $key\r\n";

    my $datagrams = send_udp_request($usock, $req_id, $req);
    my $resp = construct_udp_message($datagrams);

    is($resp,"DELETED\r\n","Delete key $key using ASCII protocol");
}

sub udp_incr_decr_test {
    my ($req_id, $key, $val, $optype, $init_val) = @_;
    my $expected_value = 0;
    my $acmd = "incr";
    if ($optype eq "incr") {
        $expected_value = $init_val + $val;
    } else {
        $acmd = "decr";
        $expected_value = $init_val - $val;
    }

    my $req = "$acmd $key $val\r\n";

    my $datagrams = send_udp_request($usock, $req_id, $req);
    my $resp = construct_udp_message($datagrams);

    is($resp,"$expected_value\r\n","perform $acmd math operation on key $key with ASCII protocol");
}

sub construct_udp_message {
    my $datagrams = shift;
    my $num_datagram = keys (%$datagrams);
    my $msg = "";
    my $cur_dg ="";
    my $cur_udp_header ="";
    for (my $cur_dg_index = 0; $cur_dg_index < $num_datagram; $cur_dg_index++) {
        $cur_dg = $datagrams->{$cur_dg_index};
        isnt($cur_dg,"","missing datagram for segment $cur_dg_index");
        $cur_udp_header=substr($cur_dg, 0, 8);
        $msg .= substr($cur_dg,8);
    }
    return $msg;
}

sub hexify {
    my $val = shift;
    $val =~ s/(.)/sprintf("%02x", ord($1))/egs;
    return $val;
}

# returns undef on select timeout, or hashref of "seqnum" -> payload (including headers)
# verifies that resp_id is equal to id sent in request
# ensures consistency in num packets that make up response
sub send_udp_request {
    my ($sock, $reqid, $req) = @_;

    my $pkt = pack("nnnn", $reqid, 0, 1, 0);  # request id (opaque), seq num, #packets, reserved (must be 0)
    $pkt .= $req;
    my $fail = sub {
        my $msg = shift;
        warn "  FAILING send_udp because: $msg\n";
        return undef;
    };
    return $fail->("send") unless send($sock, $pkt, 0);

    my $ret = {};

    my $got = 0;   # packets got
    my $numpkts = undef;

    while (!defined($numpkts) || $got < $numpkts) {
        my $rin = '';
        vec($rin, fileno($sock), 1) = 1;
        my $rout;
        return $fail->("timeout after $got packets") unless
            select($rout = $rin, undef, undef, 1.5);

        my $res;
        my $sender = $sock->recv($res, 1500, 0);
        my ($resid, $seq, $this_numpkts, $resv) = unpack("nnnn", substr($res, 0, 8));
        die "Response ID of $resid doesn't match request if of $reqid" unless $resid == $reqid;
        die "Reserved area not zero" unless $resv == 0;
        die "num packets changed midstream!" if defined $numpkts && $this_numpkts != $numpkts;
        $numpkts = $this_numpkts;
        $ret->{$seq} = $res;
        $got++;
    }
    return $ret;
}


__END__
    $sender = recv($usock, $ans, 1050, 0);

__END__
    $usock->send


    ($hispaddr = recv(SOCKET, $rtime, 4, 0))        || die "recv: $!";
($port, $hisiaddr) = sockaddr_in($hispaddr);
$host = gethostbyaddr($hisiaddr, AF_INET);
$histime = unpack("N", $rtime) - $SECS_of_70_YEARS ;

