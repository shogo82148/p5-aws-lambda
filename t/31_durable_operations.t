use strict;
use warnings;
use utf8;

use Test::More;
use Test::Deep;
use JSON::XS qw(decode_json);
use FindBin;
use lib "$FindBin::Bin/lib";
use DurableServiceMock;
use AWS::Lambda::DurableExecution;
use AWS::Lambda::DurableExecution::Serdes;
use AWS::Lambda::DurableExecution::Retry qw(create_wait_strategy retry_none);

sub capture_stderr(&) {
    my $code = shift;
    my $buf = '';
    open my $fh, '>', \$buf or die $!;
    local *STDERR = $fh;
    $code->();
    close $fh;
    return $buf;
}

subtest 'wait' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my %calls;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $a = $ctx->step('before', sub { $calls{before}++; 1 });
        $ctx->wait('pause', { minutes => 1, seconds => 30 });
        my $b = $ctx->step('after', sub { $calls{after}++; 2 });
        return $a + $b;
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    my ($wait) = $mock->find_operations(Type => 'WAIT');
    is $wait->{_wait_seconds}, 90;
    is $wait->{Name}, 'pause';
    is_deeply \%calls, { before => 1 };

    $mock->advance;
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is decode_json($out->{Result}), 3;
    is_deeply \%calls, { before => 1, after => 1 };
};

subtest 'invalid wait duration' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub { $_[1]->wait(0); 'ok' }, client => $mock);
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::Validation';
};

subtest 'create_callback' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my @sent;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $cb = $ctx->create_callback('approval', { timeout => 3600, heartbeat_timeout => 60 });
        $ctx->step('send', sub { push @sent, $cb->callback_id; 1 });
        return { result => $cb->result };
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    is_deeply \@sent, ['callback' . ($sent[0] =~ /(\d+)/)[0]];
    my ($cb) = $mock->find_operations(Type => 'CALLBACK');
    is_deeply $cb->{_callback_options}, { TimeoutSeconds => 3600, HeartbeatTimeoutSeconds => 60 };

    # still pending
    $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    is scalar @sent, 1;

    $mock->complete_callback($sent[0], result => '{"ok":true}');
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { result => '{"ok":true}' }, 'raw string by default';
    is scalar @sent, 1;
};

subtest 'create_callback with json serdes' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $id;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $cb = $ctx->create_callback({ serdes => AWS::Lambda::DurableExecution::Serdes->json });
        $id = $cb->callback_id;
        return $cb->result;
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    $mock->complete_callback($id, result => '{"ok":true}');
    my $out = $mock->invoke($handler);
    is_deeply decode_json($out->{Result}), { ok => JSON::XS::true };
};

subtest 'wait_for_callback' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my @submitted;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->wait_for_callback('approval', sub {
            my ($callback_id, $step) = @_;
            push @submitted, $callback_id;
        }, { timeout => 100 });
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    is scalar @submitted, 1;
    my ($child) = $mock->find_operations(Type => 'CONTEXT');
    is $child->{SubType}, 'WaitForCallback';
    is $child->{Name}, 'approval';
    my ($cb) = $mock->find_operations(Type => 'CALLBACK');
    is $cb->{ParentId}, $child->{Id};
    is $cb->{Name}, 'approval create callback id';
    my ($step) = $mock->find_operations(Type => 'STEP');
    is $step->{Name}, 'approval submitter';

    $mock->complete_callback($submitted[0], result => 'approved');
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is decode_json($out->{Result}), 'approved';
    is scalar @submitted, 1;
    is $mock->operation($child->{Id})->{Status}, 'SUCCEEDED';

    $out = $mock->invoke($handler);
    is decode_json($out->{Result}), 'approved', 'replay';
};

subtest 'wait_for_callback failure' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my ($id, $caught);
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval { $ctx->wait_for_callback(sub { $id = shift }) };
        $caught = $@;
        die $caught if ref $caught && $caught->isa('AWS::Lambda::DurableExecution::Suspend');
        return ref $caught;
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    $mock->complete_callback($id, status => 'TIMED_OUT', error => { ErrorType => 'Callback.Timeout', ErrorMessage => 'timed out' });
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is decode_json($out->{Result}), 'AWS::Lambda::DurableExecution::Error::Callback';
    is $caught->message, 'timed out';

    $out = $mock->invoke($handler);
    is decode_json($out->{Result}), 'AWS::Lambda::DurableExecution::Error::Callback', 'replay raises the same error';
};

subtest 'invoke' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = $ctx->invoke('other-function:live', { x => 1 }, { name => 'call-other', tenant_id => 't1' });
        return { got => $r };
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    my ($inv) = $mock->find_operations(Type => 'CHAINED_INVOKE');
    is $inv->{Name}, 'call-other';
    is_deeply decode_json($inv->{_invoke}{payload}), { x => 1 };
    is_deeply $inv->{_invoke}{options}, { FunctionName => 'other-function:live', TenantId => 't1' };

    $mock->complete_invoke($inv->{Id}, result => '{"y":2}');
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { got => { y => 2 } };
};

subtest 'wait_for_callback with json serdes' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $id;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = $ctx->wait_for_callback(sub { $id = shift }, { serdes => AWS::Lambda::DurableExecution::Serdes->json });
        return { got => $r };
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    $mock->complete_callback($id, result => '{"ok":true}');
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { got => { ok => JSON::XS::true } };
    my ($child) = $mock->find_operations(SubType => 'WaitForCallback');
    is $child->{ContextDetails}{Result}, '{"ok":true}', 'the child context checkpoints a string';

    $out = $mock->invoke($handler);
    is_deeply decode_json($out->{Result}), { got => { ok => JSON::XS::true } }, 'replay';
};

subtest 'wait_for_callback with a long name' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $name = 'a' x 250;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->wait_for_callback($name, sub {});
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    my ($cb) = $mock->find_operations(Type => 'CALLBACK');
    is length $cb->{Name}, 256;
    like $cb->{Name}, qr/^a+ create callback id$/;
    my ($step) = $mock->find_operations(Type => 'STEP');
    is length $step->{Name}, 256;
    like $step->{Name}, qr/^a+ submitter$/;
};

subtest 'callback timeouts can be zero' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $cb = $ctx->create_callback({ timeout => 0, heartbeat_timeout => 0 });
        return $cb->result;
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    my ($cb) = $mock->find_operations(Type => 'CALLBACK');
    is_deeply $cb->{_callback_options}, { TimeoutSeconds => 0, HeartbeatTimeoutSeconds => 0 };
};

subtest 'cancelled invoke' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->invoke('other', {});
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    my ($inv) = $mock->find_operations(Type => 'CHAINED_INVOKE');
    $mock->complete_invoke($inv->{Id}, status => 'CANCELLED');
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::Invoke';
};

subtest 'invoke failure' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->invoke('other', {});
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    my ($inv) = $mock->find_operations(Type => 'CHAINED_INVOKE');
    $mock->complete_invoke($inv->{Id}, status => 'FAILED', error => { ErrorType => 'Boom', ErrorMessage => 'boom' });
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::Invoke';
    is $out->{Error}{ErrorMessage}, 'boom';
};

subtest 'run_in_child_context' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = $ctx->run_in_child_context('group', sub {
            my $child = shift;
            my $a = $child->step('a', sub { $count++; 1 });
            my $b = $child->run_in_child_context(sub {
                my $grandchild = shift;
                return $grandchild->step('b', sub { $count++; 2 });
            });
            return $a + $b;
        });
        $ctx->wait(1);
        return $r;
    }, client => $mock);

    my $out = $mock->run($handler);
    is $out->{Status}, 'SUCCEEDED';
    is decode_json($out->{Result}), 3;
    is $count, 2;

    my $md5 = sub { substr(Digest::MD5::md5_hex($_[0]), 0, 16) };
    my $group = $mock->operation($md5->('1'));
    is $group->{Type}, 'CONTEXT';
    is $group->{SubType}, 'RunInChildContext';
    is $group->{ContextDetails}{Result}, '3';
    my $a = $mock->operation($md5->('1-1'));
    is $a->{Name}, 'a';
    is $a->{ParentId}, $group->{Id};
    my $b = $mock->operation($md5->('1-2-1'));
    is $b->{Name}, 'b';
    is $b->{ParentId}, $md5->('1-2');
    is $mock->operation($md5->('2'))->{Type}, 'WAIT';
};

subtest 'child context failure' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $caught;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval { $ctx->run_in_child_context(sub { die "inner error\n" }) };
        $caught = $@;
        return 'ok';
    }, client => $mock);
    $mock->invoke($handler);
    isa_ok $caught, 'AWS::Lambda::DurableExecution::Error::ChildContext';
    is $caught->message, 'inner error';
    my ($ctx_op) = $mock->find_operations(Type => 'CONTEXT');
    is $ctx_op->{Status}, 'FAILED';
    undef $caught;
    $mock->invoke($handler);
    isa_ok $caught, 'AWS::Lambda::DurableExecution::Error::ChildContext';
};

subtest 'large child result is replayed' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::Context::CHECKPOINT_SIZE_LIMIT = 50;
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = $ctx->run_in_child_context(sub {
            my $child = shift;
            return $child->step(sub { $count++; 'y' x 100 });
        });
        $ctx->wait(1);
        return length $r;
    }, client => $mock);
    my $out = $mock->run($handler);
    is decode_json($out->{Result}), 100;
    is $count, 1;
    my ($ctx_op) = $mock->find_operations(Type => 'CONTEXT');
    ok $ctx_op->{ContextDetails}{ReplayChildren};
    is $ctx_op->{ContextDetails}{Result}, '', 'the large result is not stored';
};

subtest 'wait_for_condition' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my @seen;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        return $ctx->wait_for_condition('poll', sub {
            my ($state, $check) = @_;
            push @seen, [$state->{n}, $check->attempt];
            return { n => $state->{n} + 1 };
        }, {
            initial_state => { n => 0 },
            wait_strategy => create_wait_strategy(
                should_continue_polling => sub { $_[0]->{n} < 3 },
                initial_delay => 2,
                jitter => 'none',
            ),
        });
    }, client => $mock);
    my $out = $mock->run($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), { n => 3 };
    is_deeply \@seen, [[0, 1], [1, 2], [2, 3]];
    my ($op) = $mock->find_operations(Type => 'STEP');
    is $op->{SubType}, 'WaitForCondition';
};

subtest 'non-deterministic' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $name = 'first';
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        $ctx->step($name, sub { 1 });
        $ctx->wait(1);
        return 'ok';
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';
    $name = 'changed';
    my $out;
    capture_stderr { $out = $mock->invoke($handler) };
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::NonDeterministic';
    like $out->{Error}{ErrorMessage}, qr/name checkpoint='first' current='changed'/;
};

subtest 'retryable checkpoint error' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        $ctx->step(sub { 1 });
        return 'ok';
    }, client => $mock);
    no warnings 'redefine';
    local *DurableServiceMock::checkpoint = sub {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(message => 'throttled', retryable => 1);
    };
    eval { $mock->invoke($handler) };
    isa_ok $@, 'AWS::Lambda::DurableExecution::Error::Checkpoint', 'Lambda retries the invocation';

    local *DurableServiceMock::checkpoint = sub {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(message => 'bad request', retryable => 0);
    };
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorMessage}, 'bad request';
};

subtest 'the workflow catches an error of fetching the new state' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = eval { $ctx->step(sub { 1 }) };
        return $r // 'fallback';
    }, client => $mock);
    no warnings 'redefine';
    my $orig = \&DurableServiceMock::checkpoint;
    local *DurableServiceMock::checkpoint = sub {
        my $out = $orig->(@_);
        $out->{NewExecutionState}{NextMarker} = '0';
        return $out;
    };
    local *DurableServiceMock::get_execution_state = sub {
        AWS::Lambda::DurableExecution::Error::GetExecutionState->throw(message => 'throttled', retryable => 1);
    };
    eval { $mock->invoke($handler) };
    isa_ok $@, 'AWS::Lambda::DurableExecution::Error::GetExecutionState', 'Lambda retries the invocation';
};

subtest 'the workflow catches a checkpoint error' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $r = eval { $ctx->step(sub { 1 }) };
        return $r // 'fallback';
    }, client => $mock);
    no warnings 'redefine';
    local *DurableServiceMock::checkpoint = sub {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(message => 'throttled', retryable => 1);
    };
    eval { $mock->invoke($handler) };
    isa_ok $@, 'AWS::Lambda::DurableExecution::Error::Checkpoint', 'Lambda retries the invocation';

    local *DurableServiceMock::checkpoint = sub {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(message => 'bad request', retryable => 0);
    };
    my $out = $mock->invoke($handler);
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorMessage}, 'bad request';

    # the workflow wraps the error
    my $wrapped = durable_execution(sub {
        my ($event, $ctx) = @_;
        eval { $ctx->step(sub { 1 }) };
        die "wrapped: $@";
    }, client => $mock);
    $out = $mock->invoke($wrapped);
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorMessage}, 'bad request';
};

done_testing;
