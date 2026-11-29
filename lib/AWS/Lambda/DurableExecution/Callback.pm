package AWS::Lambda::DurableExecution::Callback;
use 5.026000;
use utf8;
use strict;
use warnings;
use AWS::Lambda::DurableExecution::Error;

sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}

sub callback_id  { $_[0]->{callback_id} }
sub operation_id { $_[0]->{operation_id} }

# Returns the result of the callback.
# It suspends the execution until the callback completes.
sub result {
    my $self = shift;
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my $op = $state->get_operation($self->{operation_id});
    if (!$op) {
        AWS::Lambda::DurableExecution::Error::Callback->throw(
            message => 'Callback operation must exist',
        );
    }
    $state->observe_operation($self->{operation_id}, $op);

    my $status = $op->{Status} // '';
    my $details = $op->{CallbackDetails} || {};
    if ($status eq 'SUCCEEDED') {
        return undef unless defined $details->{Result};
        return $self->{serdes}->deserialize($details->{Result});
    }
    if ($status eq 'FAILED' || $status eq 'CANCELLED' || $status eq 'TIMED_OUT' || $status eq 'STOPPED') {
        die AWS::Lambda::DurableExecution::Error::Callback->from_error_object(
            $details->{Error} // { ErrorMessage => "the callback is $status" },
        );
    }

    $state->suspend('Callback result not received yet. Suspending execution while waiting for result.');
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Callback - A callback of durable executions.

=head1 SYNOPSIS

    my $callback = $ctx->create_callback('approval', { timeout => 3600 });
    $ctx->step('notify', sub { notify_approver($callback->callback_id) });
    my $result = $callback->result;

=head1 METHODS

=head2 callback_id

The id of the callback. Pass it to the external system.

=head2 result

Returns the result of the callback.
It suspends the execution until the callback completes.
It dies with L<AWS::Lambda::DurableExecution::Error::Callback|AWS::Lambda::DurableExecution::Error> if the callback fails or times out.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
