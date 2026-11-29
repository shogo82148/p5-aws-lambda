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
use AWS::Lambda::DurableExecution::Retry qw(retry_none);

subtest 'map' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({ items => [1, 2, 3] });
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->map('double', $event->{items}, sub {
            my ($child, $item, $index) = @_;
            return $child->step(sub { $count++; $item * 2 });
        }, { item_namer => sub { "item-$_[1]" } });
        return {
            results => [ $batch->get_results ],
            reason  => $batch->completion_reason,
            class   => ref $batch,
        };
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    cmp_deeply decode_json($out->{Result}), {
        results => [2, 4, 6],
        reason  => 'ALL_COMPLETED',
        class   => 'AWS::Lambda::DurableExecution::BatchResult',
    };
    is $count, 3;
    my ($top) = $mock->find_operations(SubType => 'Map');
    is $top->{Name}, 'double';
    my @iters = $mock->find_operations(SubType => 'MapIteration');
    is_deeply [ map { $_->{Name} } @iters ], ['item-0', 'item-1', 'item-2'];
    is $_->{ParentId}, $top->{Id} for @iters;

    $out = $mock->invoke($handler);
    cmp_deeply decode_json($out->{Result})->{results}, [2, 4, 6], 'replay';
    is $count, 3;
};

subtest 'map with failures' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->map([1, 2, 3, 4], sub {
            my ($child, $item) = @_;
            return $child->step(sub { die "odd $item\n" if $item % 2; $item }, { retry_strategy => retry_none() });
        }, { completion_config => { tolerated_failure_count => 0 } });
        my @errors = $batch->get_errors;
        return {
            reason   => $batch->completion_reason,
            total    => $batch->total_count,
            failures => $batch->failure_count,
            error    => $errors[0]->message,
            thrown   => (eval { $batch->throw_if_error; 1 } ? 0 : ref $@),
        };
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is_deeply decode_json($out->{Result}), {
        reason   => 'FAILURE_TOLERANCE_EXCEEDED',
        total    => 1,
        failures => 1,
        error    => 'odd 1',
        thrown   => 'AWS::Lambda::DurableExecution::Error::ChildContext',
    }, 'stops after the tolerance is exceeded';
};

subtest 'min_successful' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->map([1 .. 5], sub {
            my ($child, $item) = @_;
            $count++;
            return $item;
        }, { completion_config => { min_successful => 2 } });
        return [ $batch->completion_reason, $batch->get_results ];
    }, client => $mock);
    my $out = $mock->invoke($handler);
    is_deeply decode_json($out->{Result}), ['MIN_SUCCESSFUL_REACHED', 1, 2];
    is $count, 2;
};

subtest 'parallel with suspension' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    my %calls;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->parallel('fan-out', [
            sub {
                my $child = shift;
                $child->wait(10);
                return $child->step(sub { $calls{a}++; 'a' });
            },
            { name => 'b', code => sub {
                my $child = shift;
                return $child->step(sub { $calls{b}++; 'b' });
            } },
        ]);
        return [ $batch->get_results ];
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    is_deeply \%calls, { b => 1 }, 'the second branch runs while the first one waits';

    $mock->advance;
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), ['a', 'b'];
    is_deeply \%calls, { a => 1, b => 1 };
    my @branches = $mock->find_operations(SubType => 'ParallelBranch');
    is scalar @branches, 2;
    is $branches[1]{Name}, 'b';
};

subtest 'large batch result replays children' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::Context::CHECKPOINT_SIZE_LIMIT = 100;
    my $count = 0;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->map([1 .. 3], sub {
            my ($child, $item) = @_;
            return $child->step(sub { $count++; 'z' x 40 });
        });
        $ctx->wait(1);
        return [ map { length } $batch->get_results ];
    }, client => $mock);
    my $out = $mock->run($handler);
    is_deeply decode_json($out->{Result}), [40, 40, 40];
    is $count, 3;
    my ($top) = $mock->find_operations(SubType => 'Map');
    ok $top->{ContextDetails}{ReplayChildren};
    is decode_json($top->{ContextDetails}{Result})->{successCount}, 3, 'summary';
};

subtest 'large parallel result replays the same branches' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::Context::CHECKPOINT_SIZE_LIMIT = 100;
    my %calls;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->parallel([
            sub {
                my $child = shift;
                $child->wait(10);
                return $child->step(sub { $calls{a}++; 'a' x 200 });
            },
            sub {
                my $child = shift;
                return $child->step(sub { $calls{b}++; 'b' x 200 });
            },
        ], { completion_config => { min_successful => 1 } });
        $ctx->wait(1);
        return [ map { substr $_ // '', 0, 1 } map { $_->{result} } $batch->all ];
    }, client => $mock);

    my $out = $mock->invoke($handler);
    is $out->{Status}, 'PENDING';
    my ($top) = $mock->find_operations(SubType => 'Parallel');
    is $top->{Status}, 'SUCCEEDED';
    ok $top->{ContextDetails}{ReplayChildren};

    # the wait of the first branch completes before the replay.
    $mock->advance;
    $out = $mock->invoke($handler);
    is $out->{Status}, 'SUCCEEDED';
    is_deeply decode_json($out->{Result}), ['', 'b'], 'the replay returns the same result';
    is_deeply \%calls, { b => 1 }, 'the abandoned branch does not run';
    my @steps = $mock->find_operations(Type => 'STEP');
    is scalar @steps, 1, 'the abandoned branch does not checkpoint';
};

subtest 'large batch replay with fewer branches' => sub {
    my $mock = DurableServiceMock->new;
    $mock->start({});
    local $AWS::Lambda::DurableExecution::Context::CHECKPOINT_SIZE_LIMIT = 100;
    my $n = 2;
    my $handler = durable_execution(sub {
        my ($event, $ctx) = @_;
        my $batch = $ctx->map([1 .. $n], sub {
            my ($child, $item) = @_;
            return $child->step(sub { 'z' x 100 });
        });
        $ctx->wait(1);
        return scalar $batch->get_results;
    }, client => $mock);
    is $mock->invoke($handler)->{Status}, 'PENDING';

    $n = 1;
    $mock->advance;
    my $out;
    {
        local *STDERR;
        open STDERR, '>', \my $buf;
        $out = $mock->invoke($handler);
    }
    is $out->{Status}, 'FAILED';
    is $out->{Error}{ErrorType}, 'AWS::Lambda::DurableExecution::Error::NonDeterministic';
    like $out->{Error}{ErrorMessage}, qr/the checkpoint has 2 branches, but the current batch has 1 branches/;
};

done_testing;
