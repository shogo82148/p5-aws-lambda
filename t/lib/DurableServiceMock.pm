package DurableServiceMock;
use 5.026000;
use strict;
use warnings;
use JSON::XS ();
use Storable qw(dclone);
use AWS::Lambda::DurableExecution::Error;

# An in-memory mock of the durable execution service.
# It implements the client interface (checkpoint and get_execution_state),
# and drives invocations of a durable handler.

my $JSON = JSON::XS->new->allow_nonref->canonical;

sub new {
    my ($class, %args) = @_;
    my $self = bless {
        arn          => $args{arn} // 'arn:aws:lambda:us-east-1:123456789012:function:test:$LATEST/durable-execution/exec-name/exec-id',
        operations   => {},
        order        => [],
        token_seq    => 0,
        token        => undef,
        calls        => [],
        page_size    => $args{page_size}, # paginate the initial state if set
        updated      => {},
        revoke_token => $args{revoke_token}, # code ref: return true to omit the token
        invocations  => 0,
        completed    => undef,
    }, $class;
    $self->{token} = $self->_next_token;
    return $self;
}

sub arn { $_[0]->{arn} }
sub calls { $_[0]->{calls} }
sub invocations { $_[0]->{invocations} }

sub _next_token {
    my $self = shift;
    $self->{token_seq}++;
    return "token$self->{token_seq}";
}

sub execution_id {
    my $self = shift;
    my @parts = split m{/}, $self->{arn};
    return $parts[-1];
}

sub start {
    my ($self, $input) = @_;
    $self->_put({
        Id               => $self->execution_id,
        Type             => 'EXECUTION',
        Status           => 'STARTED',
        StartTimestamp   => 1700000000000,
        ExecutionDetails => { InputPayload => $JSON->encode($input // {}) },
    });
}

sub _put {
    my ($self, $op) = @_;
    push @{ $self->{order} }, $op->{Id} unless $self->{operations}{ $op->{Id} };
    $self->{operations}{ $op->{Id} } = $op;
}

sub operation {
    my ($self, $id) = @_;
    return $self->{operations}{$id};
}

# all operations except the EXECUTION
sub user_operations {
    my $self = shift;
    return grep { $_->{Type} ne 'EXECUTION' } map { $self->{operations}{$_} } @{ $self->{order} };
}

sub find_operations {
    my ($self, %cond) = @_;
    return grep {
        my $op = $_;
        !grep { ($op->{$_} // '') ne $cond{$_} } keys %cond;
    } $self->user_operations;
}

# client interface
sub checkpoint {
    my ($self, %args) = @_;
    push @{ $self->{calls} }, { method => 'checkpoint', updates => dclone($args{updates}) };
    if ($args{checkpoint_token} ne $self->{token}) {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(
            message   => "Invalid checkpoint token: $args{checkpoint_token}",
            retryable => 1,
        );
    }
    # validate the updates like the service does.
    for my $u (@{ $args{updates} }) {
        die "Payload must be a string" if ref $u->{Payload};
        die "Name is too long" if defined $u->{Name} && length $u->{Name} > 256;
    }
    my @changed;
    for my $u (@{ $args{updates} }) {
        my $op = $self->_apply($u);
        push @changed, dclone($op) if $op;
    }
    my $revoke = $self->{revoke_token} && $self->{revoke_token}->($args{updates});
    my $is_terminal = grep { $_->{Type} eq 'EXECUTION' } @{ $args{updates} };
    $self->{token} = $self->_next_token;
    return {
        (($revoke || $is_terminal) ? () : (CheckpointToken => $self->{token})),
        NewExecutionState => { Operations => \@changed },
    };
}

sub get_execution_state {
    my ($self, %args) = @_;
    push @{ $self->{calls} }, { method => 'get_execution_state', marker => $args{marker} };
    if (($args{checkpoint_token} // '') ne $self->{token}) {
        AWS::Lambda::DurableExecution::Error::GetExecutionState->throw(
            message   => 'Invalid checkpoint token: ' . ($args{checkpoint_token} // ''),
            retryable => 1,
        );
    }
    my $start = $args{marker};
    my @ops = map { dclone($self->{operations}{$_}) } @{ $self->{order} };
    my $size = $self->{page_size} // scalar @ops;
    my @page = grep { defined } @ops[$start .. $start + $size - 1];
    my $next = $start + $size < @ops ? $start + $size : undef;
    return {
        Operations => \@page,
        (defined $next ? (NextMarker => "$next") : ()),
    };
}

my $callback_seq = 0;

sub _apply {
    my ($self, $u) = @_;
    my $id = $u->{Id};
    my $op = $self->{operations}{$id};
    my $type = $u->{Type};
    my $action = $u->{Action};
    my %details_key = (
        STEP           => 'StepDetails',
        CONTEXT        => 'ContextDetails',
        CALLBACK       => 'CallbackDetails',
        CHAINED_INVOKE => 'ChainedInvokeDetails',
        WAIT           => 'WaitDetails',
    );

    if ($type eq 'EXECUTION') {
        $op->{Status} = $action eq 'SUCCEED' ? 'SUCCEEDED' : 'FAILED';
        $self->{completed} = { Status => $op->{Status}, Result => $u->{Payload}, Error => $u->{Error} };
        return $op;
    }

    if ($action eq 'START') {
        die "operation $id already started" if $op && $type ne 'STEP';
        $op //= {
            Id             => $id,
            Type           => $type,
            (defined $u->{SubType}  ? (SubType  => $u->{SubType})  : ()),
            (defined $u->{Name}     ? (Name     => $u->{Name})     : ()),
            (defined $u->{ParentId} ? (ParentId => $u->{ParentId}) : ()),
            StartTimestamp => 1700000000000,
        };
        $op->{Status} = 'STARTED';
        if ($type eq 'STEP') {
            $op->{StepDetails} //= { Attempt => 0 };
        } elsif ($type eq 'WAIT') {
            $op->{WaitDetails} = { ScheduledEndTimestamp => 1700000000000 + $u->{WaitOptions}{WaitSeconds} * 1000 };
            $op->{_wait_seconds} = $u->{WaitOptions}{WaitSeconds};
        } elsif ($type eq 'CALLBACK') {
            $callback_seq++;
            $op->{CallbackDetails} = { CallbackId => "callback$callback_seq" };
            $op->{_callback_options} = $u->{CallbackOptions};
        } elsif ($type eq 'CHAINED_INVOKE') {
            $op->{ChainedInvokeDetails} = {};
            $op->{_invoke} = { payload => $u->{Payload}, options => $u->{ChainedInvokeOptions} };
        } elsif ($type eq 'CONTEXT') {
            $op->{ContextDetails} = {};
        }
        $self->_put($op);
        return $op;
    }

    die "operation $id is not started" unless $op;
    my $key = $details_key{$type};
    if ($action eq 'SUCCEED') {
        $op->{Status} = 'SUCCEEDED';
        $op->{$key}{Result} = $u->{Payload} if defined $u->{Payload};
        if ($u->{ContextOptions} && $u->{ContextOptions}{ReplayChildren}) {
            $op->{$key}{ReplayChildren} = JSON::XS::true;
        }
    } elsif ($action eq 'FAIL') {
        $op->{Status} = 'FAILED';
        $op->{$key}{Error} = $u->{Error};
    } elsif ($action eq 'RETRY') {
        $op->{Status} = 'PENDING';
        $op->{StepDetails}{Attempt}++;
        $op->{StepDetails}{Error} = $u->{Error} if $u->{Error};
        $op->{StepDetails}{Result} = $u->{Payload} if defined $u->{Payload};
        $op->{_retry_delay} = $u->{StepOptions}{NextAttemptDelaySeconds};
    } else {
        die "unknown action $action";
    }
    return $op;
}

# simulate the passage of time: elapse waits and step retries.
sub advance {
    my $self = shift;
    for my $op ($self->user_operations) {
        if ($op->{Type} eq 'WAIT' && $op->{Status} eq 'STARTED') {
            $op->{Status} = 'SUCCEEDED';
            $self->{updated}{ $op->{Id} } = 1;
        } elsif ($op->{Type} eq 'STEP' && $op->{Status} eq 'PENDING') {
            $op->{Status} = 'READY';
            $self->{updated}{ $op->{Id} } = 1;
        }
    }
}

sub complete_callback {
    my ($self, $callback_id, %args) = @_;
    my ($op) = grep { $_->{Type} eq 'CALLBACK' && $_->{CallbackDetails}{CallbackId} eq $callback_id } $self->user_operations;
    die "callback $callback_id is not found" unless $op;
    if (exists $args{result}) {
        $op->{Status} = 'SUCCEEDED';
        $op->{CallbackDetails}{Result} = $args{result};
    } else {
        $op->{Status} = $args{status} // 'FAILED';
        $op->{CallbackDetails}{Error} = $args{error};
    }
    $self->{updated}{ $op->{Id} } = 1;
}

sub complete_invoke {
    my ($self, $id, %args) = @_;
    my $op = $self->{operations}{$id} or die "invoke $id is not found";
    if (exists $args{result}) {
        $op->{Status} = 'SUCCEEDED';
        $op->{ChainedInvokeDetails}{Result} = $args{result};
    } else {
        $op->{Status} = $args{status} // 'FAILED';
        $op->{ChainedInvokeDetails}{Error} = $args{error};
    }
    $self->{updated}{ $op->{Id} } = 1;
}

# invoke the handler once.
sub invoke {
    my ($self, $handler, %args) = @_;
    $self->{invocations}++;
    my @ops = map { dclone($self->{operations}{$_}) } @{ $self->{order} };
    for my $op (@ops) {
        delete $op->{$_} for grep { /^_/ } keys %$op;
    }
    my %initial = (Operations => \@ops);
    if (my $size = $self->{page_size}) {
        if (@ops > $size) {
            $initial{Operations} = [ @ops[0 .. $size - 1] ];
            $initial{NextMarker} = "$size";
        }
    }
    my $payload = {
        DurableExecutionArn   => $self->{arn},
        CheckpointToken       => $self->{token},
        InitialExecutionState => \%initial,
        UpdatedOperationIds   => [ sort keys %{ $self->{updated} } ],
    };
    $self->{updated} = {};
    my $output = $handler->($payload, $args{lambda_context});
    # the response must be serializable as JSON
    JSON::XS->new->utf8->encode($output);
    return $output;
}

# invoke the handler until it completes.
sub run {
    my ($self, $handler, %args) = @_;
    my $max = $args{max_invocations} // 20;
    my $on_pending = $args{on_pending};
    for (1 .. $max) {
        my $out = $self->invoke($handler, %args);
        return $out if $out->{Status} ne 'PENDING';
        $on_pending->($self, $out) if $on_pending;
        $self->advance;
    }
    die "the execution did not complete in $max invocations";
}

1;
