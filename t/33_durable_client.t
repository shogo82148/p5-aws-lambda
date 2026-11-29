use strict;
use warnings;
use utf8;

use Test::More;
use Test::TCP;
use HTTP::Server::PSGI;
use JSON::XS qw(decode_json encode_json);
use AWS::Lambda::DurableExecution::Client;

subtest 'signature v4 test suite: get-vanilla' => sub {
    # https://docs.aws.amazon.com/general/latest/gr/signature-v4-test-suite.html
    my $client = AWS::Lambda::DurableExecution::Client->new(
        region      => 'us-east-1',
        service     => 'service',
        endpoint    => 'https://example.amazonaws.com',
        credentials => {
            access_key_id     => 'AKIDEXAMPLE',
            secret_access_key => 'wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY',
        },
    );
    my $headers = $client->_sign(
        method  => 'GET',
        path    => '/',
        query   => '',
        content => '',
        now     => 1440938160, # 20150830T123600Z
    );
    is $headers->{'x-amz-date'}, '20150830T123600Z';
    is $headers->{authorization},
        'AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, '
        . 'SignedHeaders=host;x-amz-date, '
        . 'Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31';
};

my $arn = 'arn:aws:lambda:us-east-1:123456789012:function:test:$LATEST/durable-execution/name/id';

my $server = Test::TCP->new(
    listen => 1,
    code   => sub {
        my $sock = shift;
        HTTP::Server::PSGI->new(listen_sock => $sock)->run(sub {
            my $env = shift;
            my $body = '';
            $env->{'psgi.input'}->read($body, $env->{CONTENT_LENGTH} // 0);
            my $echo = {
                method        => $env->{REQUEST_METHOD},
                uri           => $env->{REQUEST_URI},
                authorization => $env->{HTTP_AUTHORIZATION},
                token         => $env->{HTTP_X_AMZ_SECURITY_TOKEN},
                body          => ($body ne '' ? decode_json($body) : undef),
            };
            if ($env->{REQUEST_URI} =~ /checkpoint/ && $echo->{body}{CheckpointToken} eq 'bad') {
                return [400, ['Content-Type' => 'application/json', 'X-Amzn-ErrorType' => 'InvalidParameterValueException'],
                    [encode_json({ Type => 'User', message => 'Invalid checkpoint token: bad' })]];
            }
            if ($env->{REQUEST_URI} =~ /checkpoint/ && $echo->{body}{CheckpointToken} eq 'denied') {
                return [403, ['Content-Type' => 'application/json', 'X-Amzn-ErrorType' => 'AccessDeniedException'],
                    [encode_json({ message => 'denied' })]];
            }
            return [200, ['Content-Type' => 'application/json'], [encode_json({
                CheckpointToken   => 'next',
                NewExecutionState => { Operations => [] },
                echo              => $echo,
            })]];
        });
    },
);

my $client = AWS::Lambda::DurableExecution::Client->new(
    region      => 'us-east-1',
    endpoint    => 'http://127.0.0.1:' . $server->port,
    credentials => sub {
        return { access_key_id => 'AKID', secret_access_key => 'SECRET', session_token => 'SESSION' };
    },
);

subtest 'checkpoint' => sub {
    my $out = $client->checkpoint(
        durable_execution_arn => $arn,
        checkpoint_token      => 'tok',
        updates               => [{ Id => 'x', Type => 'STEP', Action => 'START' }],
    );
    is $out->{CheckpointToken}, 'next';
    my $echo = $out->{echo};
    is $echo->{method}, 'POST';
    is $echo->{uri}, '/2025-12-01/durable-executions/arn%3Aaws%3Alambda%3Aus-east-1%3A123456789012%3Afunction%3Atest%3A%24LATEST%2Fdurable-execution%2Fname%2Fid/checkpoint';
    like $echo->{authorization}, qr{^AWS4-HMAC-SHA256 Credential=AKID/\d{8}/us-east-1/lambda/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, Signature=[0-9a-f]{64}$};
    is $echo->{token}, 'SESSION';
    my $client_token = delete $echo->{body}{ClientToken};
    like $client_token, qr/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/, 'ClientToken is generated';
    is_deeply $echo->{body}, { CheckpointToken => 'tok', Updates => [{ Id => 'x', Type => 'STEP', Action => 'START' }] };

    $out = $client->checkpoint(
        durable_execution_arn => $arn,
        checkpoint_token      => 'tok',
        client_token          => 'my-token',
        updates               => [],
    );
    is $out->{echo}{body}{ClientToken}, 'my-token', 'the caller can supply ClientToken';
};

subtest 'get_execution_state' => sub {
    my $out = $client->get_execution_state(
        durable_execution_arn => $arn,
        checkpoint_token      => 'a+b/c=',
        marker                => 'm1',
    );
    my $echo = $out->{echo};
    is $echo->{method}, 'GET';
    like $echo->{uri}, qr{/state\?CheckpointToken=a%2Bb%2Fc%3D&Marker=m1&MaxItems=1000$};
};

subtest 'errors' => sub {
    eval {
        $client->checkpoint(durable_execution_arn => $arn, checkpoint_token => 'bad', updates => []);
    };
    my $err = $@;
    isa_ok $err, 'AWS::Lambda::DurableExecution::Error::Checkpoint';
    is $err->status_code, 400;
    is $err->error_code, 'InvalidParameterValueException';
    ok $err->is_retryable, 'a stale token is retryable';

    eval {
        $client->checkpoint(durable_execution_arn => $arn, checkpoint_token => 'denied', updates => []);
    };
    $err = $@;
    isa_ok $err, 'AWS::Lambda::DurableExecution::Error::Checkpoint';
    is $err->error_code, 'AccessDeniedException';
    ok !$err->is_retryable;

    eval { $client->checkpoint(durable_execution_arn => $arn, checkpoint_token => '', updates => []) };
    isa_ok $@, 'AWS::Lambda::DurableExecution::Error::Checkpoint';
};

subtest 'callbacks' => sub {
    my $out = $client->send_callback_failure(
        callback_id => 'cb/1',
        error       => { ErrorType => 'Rejected', ErrorMessage => 'no' },
    );
    is $out->{echo}{uri}, '/2025-12-01/durable-execution-callbacks/cb%2F1/fail';
    is_deeply $out->{echo}{body}, { ErrorType => 'Rejected', ErrorMessage => 'no' };
};

done_testing;
