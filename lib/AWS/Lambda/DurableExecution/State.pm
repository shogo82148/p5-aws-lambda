package AWS::Lambda::DurableExecution::State;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use AWS::Lambda::DurableExecution::Error;

# The state of a durable execution in one invocation.
# It holds the operations that have been checkpointed, and sends new checkpoints.

sub new {
    my $proto = shift;
    my $class = ref $proto || $proto;
    my %args = @_;
    my $arn = $args{durable_execution_arn} // croak 'durable_execution_arn is required';
    my $self = bless +{
        durable_execution_arn => $arn,
        checkpoint_token      => $args{checkpoint_token},
        client                => $args{client} // croak('client is required'),
        operations            => {},
        updated_operation_ids => { map { $_ => 1 } @{ $args{updated_operation_ids} // [] } },
        pending_updates       => [],
        token_revoked         => 0,
        suspended             => 0,
        execution_completed   => 0,
        replaying             => 0,
        fatal_error           => undef,
    }, $class;
    return $self;
}

sub durable_execution_arn { $_[0]->{durable_execution_arn} }
sub client { $_[0]->{client} }

# The id of the EXECUTION operation is the last segment of the ARN.
sub execution_operation_id {
    my $self = shift;
    my @parts = split m{/}, $self->{durable_execution_arn};
    return $parts[-1];
}

sub execution_operation {
    my $self = shift;
    my $op = $self->{operations}{ $self->execution_operation_id } or return undef;
    if (($op->{Type} // '') ne 'EXECUTION') {
        AWS::Lambda::DurableExecution::Error::Execution->throw(
            message => "The execution operation in execution state does not have EXECUTION type: " . ($op->{Type} // ''),
        );
    }
    return $op;
}

sub input_payload {
    my $self = shift;
    my $op = $self->execution_operation or return undef;
    my $details = $op->{ExecutionDetails} or return undef;
    return $details->{InputPayload};
}

sub has_prior_operations {
    my $self = shift;
    for my $op (values %{ $self->{operations} }) {
        return 1 if ($op->{Type} // '') ne 'EXECUTION';
    }
    return 0;
}

sub is_updated_operation {
    my ($self, $id) = @_;
    return $self->{updated_operation_ids}{$id};
}

# Load the initial execution state and fetch the rest of pages.
sub load {
    my ($self, $initial) = @_;
    $initial //= {};
    $self->_merge_operations($initial->{Operations});
    $self->_fetch_pages($initial->{NextMarker});
    $self->{replaying} = $self->has_prior_operations;
}

sub _fetch_pages {
    my ($self, $marker) = @_;
    while (defined $marker && $marker ne '') {
        my $out = $self->{client}->get_execution_state(
            durable_execution_arn => $self->{durable_execution_arn},
            checkpoint_token      => $self->{checkpoint_token},
            marker                => $marker,
        );
        $self->_merge_operations($out->{Operations});
        $marker = $out->{NextMarker};
    }
}

sub _merge_operations {
    my ($self, $operations) = @_;
    for my $op (@{ $operations // [] }) {
        next unless defined $op->{Id};
        $self->{operations}{ $op->{Id} } = $op;
    }
}

sub get_operation {
    my ($self, $id) = @_;
    return $self->{operations}{$id};
}

sub operations { $_[0]->{operations} }

# Queue a checkpoint. If sync is true (default), send it with queued checkpoints immediately.
sub checkpoint {
    my ($self, $update, %opts) = @_;
    my $sync = $opts{sync} // 1;
    $self->ensure_not_suspended;
    push @{ $self->{pending_updates} }, $update;
    $self->flush if $sync;
}

# Send all queued checkpoints.
sub flush {
    my $self = shift;
    my $updates = $self->{pending_updates};
    return unless @$updates;
    if ($self->{token_revoked}) {
        $self->{pending_updates} = [];
        AWS::Lambda::DurableExecution::Suspend->throw(
            message => 'Checkpoint token revoked by the service; ending invocation with PENDING.',
        );
    }

    $self->{pending_updates} = [];
    my $out = $self->_halt_on_error(sub {
        $self->{client}->checkpoint(
            durable_execution_arn => $self->{durable_execution_arn},
            checkpoint_token      => $self->{checkpoint_token},
            updates               => $updates,
        );
    });

    # A checkpoint response can omit the token.
    # 1. The batch has the terminal update of the execution. The execution is already finished.
    # 2. Otherwise, this invocation must stop checkpointing and report PENDING.
    my $execution_completed = 0;
    if (defined $out->{CheckpointToken} && $out->{CheckpointToken} ne '') {
        $self->{checkpoint_token} = $out->{CheckpointToken};
    } elsif (grep { ($_->{Type} // '') eq 'EXECUTION' } @$updates) {
        $execution_completed = 1;
        $self->{execution_completed} = 1;
    } else {
        $self->{token_revoked} = 1;
        $self->{suspended} = 1;
        AWS::Lambda::DurableExecution::Suspend->throw(
            message => 'Checkpoint token revoked by the service; ending invocation with PENDING.',
        );
    }

    my $new_state = $out->{NewExecutionState} // {};
    $self->_halt_on_error(sub {
        $self->_merge_operations($new_state->{Operations});
        $self->_fetch_pages($new_state->{NextMarker}) unless $execution_completed;
    });
    return $out;
}

# Run the code. If it fails, the state of the execution is broken,
# so the invocation must not continue even if user code catches the error.
sub _halt_on_error {
    my ($self, $code) = @_;
    my ($ok, $result, $error);
    {
        local $@;
        $ok = eval { $result = $code->(); 1 };
        $error = $@;
    }
    if (!$ok) {
        $self->{fatal_error} //= $error;
        die $error;
    }
    return $result;
}

# Suspend the execution. It never returns.
sub suspend {
    my ($self, $message) = @_;
    $self->{suspended} = 1;
    AWS::Lambda::DurableExecution::Suspend->throw(message => $message);
}

sub is_suspended { $_[0]->{suspended} }

# map and parallel keep running other branches after a branch suspends.
sub clear_suspension {
    my $self = shift;
    $self->{suspended} = 0 unless $self->{token_revoked};
}

sub is_replaying { $_[0]->{replaying} }

# The execution leaves the replay mode when it reaches an operation
# that has not completed in prior invocations.
sub observe_operation {
    my ($self, $id, $op) = @_;
    return unless $self->{replaying};
    if (!$op || $self->{updated_operation_ids}{$id} || !_is_terminal($op->{Status})) {
        $self->{replaying} = 0;
    }
}

my %TERMINAL = map { $_ => 1 } qw(SUCCEEDED FAILED CANCELLED TIMED_OUT STOPPED);
sub _is_terminal {
    my $status = shift;
    return $TERMINAL{$status // ''};
}
sub is_token_revoked { $_[0]->{token_revoked} }

# The error that halts the invocation, e.g. a failure of checkpointing.
sub fatal_error { $_[0]->{fatal_error} }

# Once an operation decided to suspend, any operation must not run anymore.
# It protects the execution from user code that catches the suspension.
sub ensure_not_suspended {
    my $self = shift;
    die $self->{fatal_error} if defined $self->{fatal_error};
    if ($self->{suspended}) {
        AWS::Lambda::DurableExecution::Suspend->throw(message => 'the execution is already suspended');
    }
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::State - The internal state of a durable execution.

=head1 DESCRIPTION

This is an internal module of L<AWS::Lambda::DurableExecution>.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
