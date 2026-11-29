use utf8;
use warnings;
use strict;
use AWS::Lambda::DurableExecution;

# Set the handler to "handler.handle", and enable the durable configuration of the function.
my $workflow = durable_execution(sub {
    my ($event, $ctx) = @_;

    # Steps checkpoint their results. They don't run again on replay.
    my $greeting = $ctx->step('greet', sub {
        my $step = shift;
        return "hello " . ($event->{name} // 'world');
    });

    # Suspend the execution for 10 seconds without consuming compute time.
    $ctx->wait('pause', 10);

    # Process items one by one in child contexts.
    my $batch = $ctx->map('lengths', [qw(foo barbaz)], sub {
        my ($child, $item) = @_;
        return $child->step(sub { length $item });
    });
    $batch->throw_if_error;

    return {
        greeting => $greeting,
        lengths  => [ $batch->get_results ],
    };
});

sub handle { $workflow->(@_) }

1;
