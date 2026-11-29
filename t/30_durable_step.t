use strict;
use warnings;
use utf8;

use Test::More;
use Test::Deep;
use JSON::XS qw(decode_json);
use Encode ();
use FindBin;
use lib "$FindBin::Bin/lib";
use DurableServiceMock;
use AWS::Lambda::DurableExecution;
use AWS::Lambda::DurableExecution::Retry qw(create_retry_strategy retry_none);

sub capture_stderr(&) {
    my $code = shift;
    my $buf = '';
    open my $fh, '>', \$buf or die $!;
    local *STDERR = $fh;
    $code->();
    close $fh;
    return $buf;
}

subtest 'simple steps' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({ name => 'perl' });
    my %calls;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $a = $ctx->step('greet', sub { $calls{greet}++; "hello $event->{name}" });
        my $b = $ctx->step(sub { $calls{anonymous}++; { list => [1, 2, 3] } });
        return { a => $a, b => $b };
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    cmp_deeply decode_json($out->{Result}), { a => 'hello perl', b => { list => [1, 2, 3] } };
    is_deeply \%calls, { greet => 1, anonymous => 1 };

    my @steps = $mock->user_operations;
    is scalar @steps, 2;
    is $steps[0]{Name}, 'greet';
    is $steps[0]{SubType}, 'Step';
    is $steps[0]{Status}, 'SUCCEEDED';
    is $steps[0]{Id}, substr(Digest::MD5::md5_hex('1'), 0, 16), 'positional ids are hashed';
    is $steps[1]{Id}, substr(Digest::MD5::md5_hex('2'), 0, 16);
    ok !exists $steps[1]{Name}, 'anonymous step';

    # at-least-once steps send START and SUCCEED in one checkpoint
    my @checkpoints = grep { $_->{method} eq 'checkpoint' } @{ $mock->calls };
    is scalar @checkpoints, 2;
    is_deeply [ map { $_->{Action} } @{ $checkpoints[0]{updates} } ], ['START', 'SUCCEED'];

    # replay: completed steps don't run again
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    cmp_deeply decode_json($out->{Result}), { a => 'hello perl', b => { list => [1, 2, 3] } };
    is_deeply \%calls, { greet => 1, anonymous => 1 }, 'not called again';
};

subtest 'undefined result' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = $ctx->step('nothing', sub { return undef });
        return { defined => defined $r ? 1 : 0 };
    }, client => $mock);
    my $out = $mock->run($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { defined => 0 };
    $out = $mock->invoke($handler);
    is_deeply decode_json($out->{Result}), { defined => 0 };
};

subtest 'retry' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my @attempts;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->step('flaky', sub {
            my $step = shift;
            push @attempts, $step->attempt;
            die "temporary error\n" if $step->attempt < 3;
            return 'ok';
        }, {
            retry_strategy => create_retry_strategy(max_attempts => 5, initial_delay => 1, jitter => 'none'),
        });
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING', 'suspended for retry';
    my ($step) = $mock->user_operations;
    is $step->{Status}, 'PENDING';
    is $step->{_retry_delay}, 1;
    is $step->{StepDetails}{Error}{ErrorMessage}, 'temporary error';

    $out = $mock->run($handler);
    is $out->{Status}, 'SUCCEEDED';
    is decode_json($out->{Result}), 'ok';
    is_deeply \@attempts, [1, 2, 3];
};

subtest 'retry exhausted' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $count = 0;
    my $caught;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval {
            $ctx->step('always-fail', sub {
                $count++;
                die MyError->new("failure $count");
            }, {
                retry_strategy => create_retry_strategy(max_attempts => 2, initial_delay => 1),
            });
        };
        $caught = $@;
        die $caught;
    }, client => $mock);

    my $out;
    my $stderr = capture_stderr { $out = $mock->run($handler) };
    like $stderr, qr/failure 2/, 'the error is logged';
    is $out->{Status}, 'FAILED';
    is $count, 2;
    isa_ok $caught, 'AWS::Lambda::DurableExecution::Error::Step';
    is $caught->message, 'failure 2';
    is $caught->error_type, 'MyError';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::Step';
    is $out->{Error}{ErrorMessage}, 'failure 2';

    my ($step) = $mock->user_operations;
    is $step->{Status}, 'FAILED';
    is $step->{StepDetails}{Error}{ErrorType}, 'MyError';

    # replay raises the same error
    undef $caught;
    $stderr = capture_stderr { $out = $mock->invoke($handler) };
    like $stderr, qr/failure 2/;
    is $out->{Status}, 'FAILED';
    is $count, 2, 'not called again';
    isa_ok $caught, 'AWS::Lambda::DurableExecution::Error::Step';
    is $caught->error_type, 'MyError';
};

subtest 'no retry' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = eval { $ctx->step(sub { die "boom\n" }, { retry_strategy => retry_none() }) };
        return { error => "$@" };
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { error => 'boom' };
};

subtest 'at-most-once' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->step('once', sub { $count++; 'done' }, { semantics => 'at-most-once', retry_strategy => retry_none() });
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    my @checkpoints = grep { $_->{method} eq 'checkpoint' } @{ $mock->calls };
    is scalar @checkpoints, 2, 'START is checkpointed before running';
    is_deeply [ map { $_->{Action} } @{ $checkpoints[0]{updates} } ], ['START'];

    # simulate an interruption: the step started but did not finish.
    my $mock2 = DurableServiceMock->new;
    $mock2->start({});
    my $interrupted = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->step('once', sub { die "crash\n" }, { semantics => 'at-most-once' });
    }, client => $mock2);
    # first invocation: START is recorded, then the invocation dies before checkpointing the result.
    my $real_checkpoint = \&DurableServiceMock::checkpoint;
    {
        no warnings 'redefine';
        local *DurableServiceMock::checkpoint = sub {
            my ($self, %args) = @_;
            if (grep { $_->{Action} ne 'START' } @{ $args{updates} }) {
                AWS::Lambda::DurableExecution::Error::Checkpoint->throw(message => 'lambda crashed');
            }
            return $real_checkpoint->(@_);
        };
        eval { $mock2->invoke($interrupted) };
        like $@, qr/lambda crashed/;
    }
    my ($step) = $mock2->user_operations;
    is $step->{Status}, 'STARTED';

    my $count2 = 0;
    my $caught;
    my $replay = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval { $ctx->step('once', sub { $count2++; 'done' }, { semantics => 'at-most-once', retry_strategy => retry_none() }) };
        $caught = $@;
        return 'handled';
    }, client => $mock2);
    $out = $mock2->invoke($replay);
    is $out->{Status}, 'SUCCEEDED';
    is $count2, 0, 'interrupted step is not executed again';
    isa_ok $caught, 'AWS::Lambda::DurableExecution::Error::Step';
    is $caught->error_type, 'AWS::Lambda::DurableExecution::Error::StepInterrupted';
};

subtest 'user code swallows the suspension' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval { $ctx->wait(10) };
        return 'should not succeed';
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
};

subtest 'unexpected payload' => sub {
    my $handler = durable_execution(sub { 'ok' }, client => DurableServiceMock->new);
    eval { $handler->({ foo => 'bar' }) };
    isa_ok $@, 'AWS::Lambda::DurableExecution::Error::Execution';
    like $@, qr/Unexpected payload/;
};

subtest 'pagination of the initial state' => sub {
    my $mock = DurableServiceMock->new(page_size => 2);
    $mock->start({});
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my @r = map { my $i = $_; $ctx->step("s$i", sub { $count++; $i }) } 1..5;
        return \@r;
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $count, 5;
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), [1..5];
    is $count, 5, 'all steps are replayed';
    ok scalar(grep { $_->{method} eq 'get_execution_state' } @{ $mock->calls }), 'fetched pages';
};

subtest 'revoked checkpoint token' => sub {
    my $mock = DurableServiceMock->new(revoke_token => sub { 1 });
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        $ctx->step(sub { 1 });
        $ctx->step(sub { 2 });
        return 'done';
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
};

subtest 'large result' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::RESPONSE_SIZE_LIMIT = 100;
    my $handler = durable_execution(sub {
        return 'x' x 200;
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is $out->{Result}, '';
    is $mock->{completed}{Status}, 'SUCCEEDED';
    is decode_json($mock->{completed}{Result}), 'x' x 200;
};

subtest 'large result after JSON escaping' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::RESPONSE_SIZE_LIMIT = 300;
    my $handler = durable_execution(sub {
        return '\\' x 100; # 202 bytes in the result, 400+ bytes in the response
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is $out->{Result}, '';
    is decode_json($mock->{completed}{Result}), '\\' x 100;
};

subtest 'large error' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::RESPONSE_SIZE_LIMIT = 1000;
    local $AWS::Lambda::DurableExecution::Error::FIELD_SIZE_LIMIT = 100;
    my $handler = durable_execution(sub {
        die 'あ' x 1000;
    }, client => $mock);
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    is $mock->{completed}{Status}, 'FAILED';
    my $error = $mock->{completed}{Error};
    ok length(Encode::encode_utf8($error->{ErrorMessage})) <= 100, 'the error message is truncated';
    like $error->{ErrorMessage}, qr/^あ+\.\.\.\(truncated\)$/;
};

subtest 'large custom error object' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::RESPONSE_SIZE_LIMIT = 1000;
    local $AWS::Lambda::DurableExecution::Error::FIELD_SIZE_LIMIT = 100;
    my $handler = durable_execution(sub {
        die MyHugeError->new;
    }, client => $mock);
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    my $error = $mock->{completed}{Error};
    for my $key (qw(ErrorType ErrorMessage ErrorData)) {
        ok length(Encode::encode_utf8($error->{$key})) <= 100, "$key is truncated";
    }
    is_deeply $error->{StackTrace}, [ ('x' x 40) x 2 ], 'StackTrace is truncated';
};

subtest 'large step error' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::Error::FIELD_SIZE_LIMIT = 100;
    my @seen;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = eval {
            $ctx->step(sub { die 'E' x 1000 . "\n" }, {
                retry_strategy => sub {
                    my ($error, $attempt) = @_;
                    push @seen, length "$error";
                    return { should_retry => $attempt < 2, delay => 1 };
                },
            });
        };
        die $@ if ref $@ && $@->isa('AWS::Lambda::DurableExecution::Suspend');
        return length $@->message;
    }, client => $mock);
    my $out = $mock->run($handler);
    is $out->{Status}, 'SUCCEEDED';
    ok decode_json($out->{Result}) <= 100, 'the step error is truncated';
    is_deeply \@seen, [1001, 1001], 'the retry strategy receives the original error';
    my @errors = map { $_->{Error} } grep { $_->{Error} } map { @{ $_->{updates} // [] } } @{ $mock->calls };
    is scalar @errors, 2, 'RETRY and FAIL';
    ok length($_->{ErrorMessage}) <= 100 for @errors;
};

subtest 'is_replaying' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my @log;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        push @log, ['start', $ctx->is_replaying ? 1 : 0];
        $ctx->step(sub { 1 });
        push @log, ['after step', $ctx->is_replaying ? 1 : 0];
        $ctx->wait(1);
        push @log, ['after wait', $ctx->is_replaying ? 1 : 0];
        return 'ok';
    }, client => $mock);
    $mock->run($handler);
    is_deeply \@log, [
        ['start', 0], ['after step', 0],
        ['start', 1], ['after step', 1], ['after wait', 0],
    ];
};

done_testing;

package MyError;
use overload '""' => sub { $_[0]->{message} }, fallback => 1;
sub new { my ($class, $message) = @_; bless { message => $message }, $class }

package MyHugeError;
use overload '""' => sub { 'huge error' };
sub new { bless {}, shift }
sub to_error_object {
    return {
        ErrorType    => 'T' x 2000,
        ErrorMessage => 'M' x 2000,
        ErrorData    => 'D' x 2000,
        StackTrace   => [ ('x' x 40) x 100 ],
    };
}
