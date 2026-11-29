package AWS::Lambda::DurableExecution::Context;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use Digest::MD5 qw(md5_hex);
use Encode ();
use JSON::XS ();
use POSIX qw(ceil);
use Scalar::Util qw(blessed);
use AWS::Lambda::DurableExecution::Error;
use AWS::Lambda::DurableExecution::Serdes;
use AWS::Lambda::DurableExecution::Retry ();
use AWS::Lambda::DurableExecution::Callback;
use AWS::Lambda::DurableExecution::BatchResult;

# The maximum size of a checkpointed result of a child context.
# Larger results are not checkpointed, and the child context is replayed instead.
our $CHECKPOINT_SIZE_LIMIT = 256 * 1024;

my $SERDES = 'AWS::Lambda::DurableExecution::Serdes';
my $ERROR  = 'AWS::Lambda::DurableExecution::Error';

sub new {
    my $proto = shift;
    my $class = ref $proto || $proto;
    my %args = @_;
    my $self = bless +{
        state          => $args{state} // croak('state is required'),
        lambda_context => $args{lambda_context},
        parent_id      => $args{parent_id}, # the operation id of the parent context
        prefix         => $args{prefix},    # the positional id of the parent context
        counter        => 0,
    }, $class;
    return $self;
}

sub lambda_context { $_[0]->{lambda_context} }
sub state { $_[0]->{state} }
sub durable_execution_arn { $_[0]->{state}->durable_execution_arn }
sub is_replaying { $_[0]->{state}->is_replaying }

# Operation ids are positional: "1", "2", ... in the root context, and "2-1", "2-2", ... in the child context "2".
# They are hashed into the compact form on the wire.
sub _next_id {
    my $self = shift;
    my $n = ++$self->{counter};
    my $positional = defined $self->{prefix} ? "$self->{prefix}-$n" : "$n";
    return ($positional, substr(md5_hex($positional), 0, 16));
}

sub _identity {
    my ($self, $id, $type, $sub_type, $name) = @_;
    return {
        Id       => $id,
        Type     => $type,
        SubType  => $sub_type,
        Name     => $name,
        ParentId => $self->{parent_id},
    };
}

sub _update {
    my ($self, $ident, $action, %fields) = @_;
    my $update = {
        Id     => $ident->{Id},
        Type   => $ident->{Type},
        Action => $action,
    };
    $update->{SubType}  = $ident->{SubType}  if defined $ident->{SubType};
    $update->{Name}     = $ident->{Name}     if defined $ident->{Name} && $ident->{Name} ne '';
    $update->{ParentId} = $ident->{ParentId} if defined $ident->{ParentId};
    for my $key (keys %fields) {
        $update->{$key} = $fields{$key} if defined $fields{$key};
    }
    return $update;
}

# Get the checkpointed operation, and validate that it belongs to the current operation.
sub _get_checked {
    my ($self, $ident) = @_;
    my $state = $self->{state};
    my $op = $state->get_operation($ident->{Id});
    $state->observe_operation($ident->{Id}, $op);
    return undef unless $op;

    my @mismatches;
    for my $key (qw(Type SubType Name ParentId)) {
        my $checkpoint = $op->{$key} // '';
        my $current = $ident->{$key} // '';
        next if $checkpoint eq $current;
        # old checkpoints may not have the sub type.
        next if $key eq 'SubType' && $checkpoint eq '';
        push @mismatches, sprintf "%s checkpoint=%s current=%s", lc $key, _quote($checkpoint), _quote($current);
    }
    if (@mismatches) {
        AWS::Lambda::DurableExecution::Error::NonDeterministic->throw(
            message      => "Non-deterministic operation identity at id='$ident->{Id}': " . join(', ', @mismatches),
            operation_id => $ident->{Id},
        );
    }
    return $op;
}

sub _quote {
    my $s = shift;
    return "'$s'";
}

# Errors that durable operations must not catch.
sub _is_control_error {
    my $error = shift;
    return 0 unless blessed $error;
    return $error->isa('AWS::Lambda::DurableExecution::Suspend')
        || $error->isa('AWS::Lambda::DurableExecution::Error::Execution')
        || $error->isa('AWS::Lambda::DurableExecution::Error::Invocation');
}

sub _is_suspend {
    my $error = shift;
    return blessed $error && $error->isa('AWS::Lambda::DurableExecution::Suspend');
}

sub _deserialize {
    my ($serdes, $data) = @_;
    return undef unless defined $data;
    return $serdes->deserialize($data);
}

sub _byte_length {
    my $s = shift;
    return 0 unless defined $s;
    return length(Encode::encode_utf8($s));
}

# parse arguments: ([$name,] $code [, \%config])
sub _parse_name_code_config {
    my $op = shift;
    my $name;
    if (@_ && (!defined $_[0] || !ref $_[0])) {
        $name = shift;
    }
    my $code = shift;
    croak "$op: a code reference is required" unless ref $code eq 'CODE';
    my $config = shift // {};
    croak "$op: config must be a hash reference" unless ref $config eq 'HASH';
    $name //= $config->{name};
    return ($name, $code, $config);
}

sub _semantics {
    my $config = shift;
    my $semantics = $config->{semantics} // 'at-least-once';
    $semantics =~ tr/_/-/;
    $semantics = lc $semantics;
    croak "unknown step semantics: $semantics"
        unless $semantics eq 'at-least-once' || $semantics eq 'at-most-once';
    return $semantics;
}

sub _seconds {
    my ($op, $duration, $min) = @_;
    $min //= 1;
    croak "$op: duration is required" unless defined $duration;
    my $seconds;
    if (ref $duration eq 'HASH') {
        $seconds = ($duration->{days} // 0) * 86400
            + ($duration->{hours} // 0) * 3600
            + ($duration->{minutes} // 0) * 60
            + ($duration->{seconds} // 0);
    } elsif (!ref $duration && $duration =~ /^\s*[0-9]+(?:\.[0-9]*)?\s*$/) {
        $seconds = $duration + 0;
    } else {
        croak "$op: invalid duration: $duration";
    }
    $seconds = ceil($seconds);
    if ($seconds < $min) {
        AWS::Lambda::DurableExecution::Error::Validation->throw(
            message => "$op: duration must be at least $min second" . ($min == 1 ? '' : 's'),
        );
    }
    return $seconds;
}

#### step

sub step {
    my $self = shift;
    my ($name, $func, $config) = _parse_name_code_config('step', @_);
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'STEP', $config->{sub_type} // 'Step', $name);
    my $serdes = $SERDES->coerce($config->{serdes}, $SERDES->json);
    my $at_most_once = _semantics($config) eq 'at-most-once';

    my $op = $self->_get_checked($ident);
    my $status = $op ? $op->{Status} // '' : '';
    my $details = ($op && $op->{StepDetails}) || {};

    if ($status eq 'SUCCEEDED') {
        return _deserialize($serdes, $details->{Result});
    }
    if ($status eq 'FAILED') {
        die AWS::Lambda::DurableExecution::Error::Step->from_error_object($details->{Error});
    }
    if ($status eq 'PENDING') {
        $state->suspend("Retry of the step $positional is scheduled");
    }
    if ($status eq 'STARTED' && $at_most_once) {
        # The step was interrupted in a prior invocation. It must not run again in this attempt.
        my $error = AWS::Lambda::DurableExecution::Error::StepInterrupted->new(
            message => "Step operation_id=$id name=" . ($name // '') . " was previously interrupted",
        );
        $self->_step_failed($ident, $config, $error, $op);
    }
    if (!$op || $status eq 'READY') {
        # at-most-once steps wait for the START checkpoint, so that the step never runs twice.
        # at-least-once steps send the START checkpoint with the next checkpoint.
        $state->checkpoint($self->_update($ident, 'START'), sync => $at_most_once);
        $op = $state->get_operation($id) // $op;
        $details = ($op && $op->{StepDetails}) || {};
    }

    my $attempt = ($details->{Attempt} // 0) + 1;
    my $step_context = AWS::Lambda::DurableExecution::StepContext->new(
        attempt        => $attempt,
        operation_id   => $id,
        name           => $name,
        lambda_context => $self->{lambda_context},
    );

    my ($ok, $result, $error);
    {
        local $@;
        $ok = eval { $result = $func->($step_context); 1 };
        $error = $@;
    }
    if (!$ok) {
        die $error if _is_control_error($error);
        $self->_step_failed($ident, $config, $error, $op);
    }

    my ($payload, $value);
    {
        local $@;
        $ok = eval {
            $payload = $serdes->serialize($result);
            $value = _deserialize($serdes, $payload);
            1;
        };
        $error = $@;
    }
    if (!$ok) {
        # serialization errors are not retried.
        my $error_object = $ERROR->bound_error_object($ERROR->error_object_from($error));
        $state->checkpoint($self->_update($ident, 'FAIL', Error => $error_object));
        die AWS::Lambda::DurableExecution::Error::Step->from_error_object($error_object);
    }

    $state->checkpoint($self->_update($ident, 'SUCCEED', Payload => $payload));
    return $value;
}

# Retry the step if the retry strategy decides so. It never returns.
sub _step_failed {
    my ($self, $ident, $config, $error, $op) = @_;
    my $state = $self->{state};
    my $error_object = $ERROR->bound_error_object($ERROR->error_object_from($error));
    my $strategy = $config->{retry_strategy} // AWS::Lambda::DurableExecution::Retry::retry_default();
    my $attempts = (($op && $op->{StepDetails}) || {})->{Attempt} // 0;
    my $decision = $strategy->($error, $attempts + 1) // {};

    if ($decision->{should_retry}) {
        my $delay = ceil($decision->{delay} // 1);
        $delay = 1 if $delay < 1;
        $state->checkpoint($self->_update($ident, 'RETRY',
            Error       => $error_object,
            StepOptions => { NextAttemptDelaySeconds => $delay + 0 },
        ));
        $state->suspend("Retry of the step $ident->{Id} is scheduled in $delay seconds");
    }

    $state->checkpoint($self->_update($ident, 'FAIL', Error => $error_object));
    die AWS::Lambda::DurableExecution::Error::Step->from_error_object($error_object);
}

#### wait

sub wait { ## no critic (ProhibitBuiltinHomonyms)
    my $self = shift;
    my ($name, $duration);
    if (@_ >= 2) {
        ($name, $duration) = @_;
    } else {
        ($duration) = @_;
    }
    my $seconds = _seconds('wait', $duration);
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'WAIT', 'Wait', $name);
    my $op = $self->_get_checked($ident);
    if (!$op) {
        $state->checkpoint($self->_update($ident, 'START', WaitOptions => { WaitSeconds => $seconds + 0 }));
        $op = $state->get_operation($id);
    }
    if ($op && ($op->{Status} // '') eq 'SUCCEEDED') {
        return;
    }
    $state->suspend("Wait for $seconds seconds");
}

#### callback

sub create_callback {
    my $self = shift;
    my $name;
    if (@_ && (!defined $_[0] || !ref $_[0])) {
        $name = shift;
    }
    my $config = shift // {};
    croak "create_callback: config must be a hash reference" unless ref $config eq 'HASH';
    $name //= $config->{name};
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'CALLBACK', $config->{sub_type} // 'Callback', $name);
    my $op = $self->_get_checked($ident);
    if (!$op) {
        my %options;
        # zero disables the timeout.
        $options{TimeoutSeconds} = _seconds('create_callback', $config->{timeout}, 0) + 0
            if defined $config->{timeout};
        $options{HeartbeatTimeoutSeconds} = _seconds('create_callback', $config->{heartbeat_timeout}, 0) + 0
            if defined $config->{heartbeat_timeout};
        $state->checkpoint($self->_update($ident, 'START', CallbackOptions => \%options));
        $op = $state->get_operation($id);
    }

    # Do NOT raise even if the callback failed. The error is deferred to $callback->result.
    my $callback_id = $op && $op->{CallbackDetails} && $op->{CallbackDetails}{CallbackId};
    if (!defined $callback_id) {
        AWS::Lambda::DurableExecution::Error::Callback->throw(
            message => "Missing callback details for operation: $id",
        );
    }
    return AWS::Lambda::DurableExecution::Callback->new(
        state        => $state,
        operation_id => $id,
        callback_id  => $callback_id,
        serdes       => $SERDES->coerce($config->{serdes}, $SERDES->pass_through),
    );
}

sub wait_for_callback {
    my $self = shift;
    my ($name, $submitter, $config) = _parse_name_code_config('wait_for_callback', @_);
    my %callback_config = (
        timeout           => $config->{timeout},
        heartbeat_timeout => $config->{heartbeat_timeout},
        serdes            => $config->{serdes},
    );
    my %step_config = (
        retry_strategy => $config->{retry_strategy},
    );

    my ($ok, $result, $error);
    {
        local $@;
        $ok = eval {
            $result = $self->_run_child($name, sub {
                my $ctx = shift;
                my $callback = $ctx->create_callback(_derived_name($name, 'create callback id'), \%callback_config);
                $ctx->step(_derived_name($name, 'submitter'), sub {
                    my $step_context = shift;
                    $submitter->($callback->callback_id, $step_context);
                    return undef;
                }, \%step_config);
                return $callback->result;
            }, { serdes => $SERDES->coerce($config->{serdes}, $SERDES->pass_through) }, 'WaitForCallback');
            1;
        };
        $error = $@;
    }
    return $result if $ok;

    if (blessed $error && $error->isa('AWS::Lambda::DurableExecution::Error::ChildContext')) {
        # unwrap the error of the callback
        my $type = $error->error_type // '';
        if ($type eq 'AWS::Lambda::DurableExecution::Error::Callback') {
            die AWS::Lambda::DurableExecution::Error::Callback->new(
                message     => $error->message,
                error_data  => $error->error_data,
                stack_trace => $error->stack_trace,
            );
        }
    }
    die $error;
}

# The service limits the length of operation names.
my $MAX_NAME_LENGTH = 256;

# "$name $suffix", truncated to the limit of names.
sub _derived_name {
    my ($name, $suffix) = @_;
    return $suffix unless defined $name;
    my $max = $MAX_NAME_LENGTH - length($suffix) - 1;
    $name = substr $name, 0, $max if length $name > $max;
    return "$name $suffix";
}

#### invoke

sub invoke {
    my ($self, $function_name, $payload, $config) = @_;
    croak 'invoke: function_name is required' unless defined $function_name && $function_name ne '';
    $config //= {};
    croak "invoke: config must be a hash reference" unless ref $config eq 'HASH';
    my $name = $config->{name};
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'CHAINED_INVOKE', 'ChainedInvoke', $name);
    my $payload_serdes = $SERDES->coerce($config->{payload_serdes}, $SERDES->json);
    my $result_serdes = $SERDES->coerce($config->{result_serdes}, $SERDES->json);

    my $op = $self->_get_checked($ident);
    if (!$op) {
        my %options = (FunctionName => $function_name);
        $options{TenantId} = $config->{tenant_id} if defined $config->{tenant_id};
        $state->checkpoint($self->_update($ident, 'START',
            Payload              => $payload_serdes->serialize($payload),
            ChainedInvokeOptions => \%options,
        ));
        $op = $state->get_operation($id);
    }

    my $status = $op ? $op->{Status} // '' : '';
    my $details = ($op && $op->{ChainedInvokeDetails}) || {};
    if ($status eq 'SUCCEEDED') {
        return _deserialize($result_serdes, $details->{Result});
    }
    if ($status eq 'FAILED' || $status eq 'TIMED_OUT' || $status eq 'STOPPED' || $status eq 'CANCELLED') {
        die AWS::Lambda::DurableExecution::Error::Invoke->from_error_object(
            $details->{Error} // { ErrorMessage => "the invocation of $function_name is $status" },
        );
    }
    $state->suspend("Invoke $function_name started, suspending for completion");
}

#### child context

sub run_in_child_context {
    my $self = shift;
    my ($name, $func, $config) = _parse_name_code_config('run_in_child_context', @_);
    return $self->_run_child($name, $func, $config, $config->{sub_type} // 'RunInChildContext');
}

sub _run_child {
    my ($self, $name, $func, $config, $sub_type) = @_;
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'CONTEXT', $sub_type, $name);
    my $serdes = $SERDES->coerce($config->{serdes}, $SERDES->json);

    my $op = $self->_get_checked($ident);
    my $status = $op ? $op->{Status} // '' : '';
    my $details = ($op && $op->{ContextDetails}) || {};
    my $replay_children = $status eq 'SUCCEEDED' && $details->{ReplayChildren};

    if ($status eq 'SUCCEEDED' && !$replay_children) {
        return _deserialize($serdes, $details->{Result});
    }
    if ($status eq 'FAILED') {
        die AWS::Lambda::DurableExecution::Error::ChildContext->from_error_object($details->{Error});
    }
    if (!$op) {
        $state->checkpoint($self->_update($ident, 'START'), sync => 0);
    }

    my $child = $self->new(
        state          => $state,
        lambda_context => $self->{lambda_context},
        parent_id      => $id,
        prefix         => $positional,
    );
    my ($ok, $result, $error, $payload, $value);
    {
        local $@;
        $ok = eval {
            $result = $func->($child);
            $payload = $serdes->serialize($result);
            $value = _deserialize($serdes, $payload);
            1;
        };
        $error = $@;
    }
    if (!$ok) {
        die $error if _is_control_error($error);
        my $error_object = $ERROR->bound_error_object($ERROR->error_object_from($error));
        $state->checkpoint($self->_update($ident, 'FAIL', Error => $error_object)) unless $replay_children;
        die AWS::Lambda::DurableExecution::Error::ChildContext->from_error_object($error_object);
    }

    # The child context was executed again, because the result was too large to checkpoint.
    return $value if $replay_children;

    my $checkpoint_payload = $payload;
    my %options;
    if (_byte_length($payload) > $CHECKPOINT_SIZE_LIMIT) {
        # The result is too large. Replay the children to reconstruct the result.
        $options{ContextOptions} = { ReplayChildren => JSON::XS::true };
        $checkpoint_payload = $config->{summary_generator} ? $config->{summary_generator}->($result) : '';
    }
    $state->checkpoint($self->_update($ident, 'SUCCEED', Payload => $checkpoint_payload, %options));
    return $value;
}

#### wait for condition

sub wait_for_condition {
    my $self = shift;
    my ($name, $check, $config) = _parse_name_code_config('wait_for_condition', @_);
    my $wait_strategy = $config->{wait_strategy} // croak 'wait_for_condition: wait_strategy is required';
    my $state = $self->{state};
    $state->ensure_not_suspended;

    my ($positional, $id) = $self->_next_id;
    my $ident = $self->_identity($id, 'STEP', 'WaitForCondition', $name);
    my $serdes = $SERDES->coerce($config->{serdes}, $SERDES->json);

    my $op = $self->_get_checked($ident);
    my $status = $op ? $op->{Status} // '' : '';
    my $details = ($op && $op->{StepDetails}) || {};
    if ($status eq 'SUCCEEDED') {
        return _deserialize($serdes, $details->{Result});
    }
    if ($status eq 'FAILED') {
        die AWS::Lambda::DurableExecution::Error::WaitForCondition->from_error_object($details->{Error});
    }
    if ($status eq 'PENDING') {
        $state->suspend("wait_for_condition $positional will retry later");
    }
    if ($status ne 'STARTED') {
        $state->checkpoint($self->_update($ident, 'START'), sync => 0);
    }

    my ($ok, $error, $serialized, $value, $decision);
    {
        local $@;
        $ok = eval {
            my $current;
            if (($status eq 'STARTED' || $status eq 'READY') && defined $details->{Result}) {
                $current = _deserialize($serdes, $details->{Result});
            } else {
                $current = _deserialize($serdes, $serdes->serialize($config->{initial_state}));
            }
            my $attempt = ($details->{Attempt} // 0) + 1;
            my $check_context = AWS::Lambda::DurableExecution::StepContext->new(
                attempt        => $attempt,
                operation_id   => $id,
                name           => $name,
                lambda_context => $self->{lambda_context},
            );
            my $new_state = $check->($current, $check_context);
            $serialized = $serdes->serialize($new_state);
            $value = _deserialize($serdes, $serialized);
            $decision = $wait_strategy->($value, $attempt) // {};
            1;
        };
        $error = $@;
    }
    if (!$ok) {
        die $error if _is_control_error($error);
        my $error_object = $ERROR->bound_error_object($ERROR->error_object_from($error));
        $state->checkpoint($self->_update($ident, 'FAIL', Error => $error_object));
        die AWS::Lambda::DurableExecution::Error::WaitForCondition->from_error_object($error_object);
    }

    if (!$decision->{should_continue}) {
        $state->checkpoint($self->_update($ident, 'SUCCEED', Payload => $serialized));
        return $value;
    }

    my $delay = ceil($decision->{delay} // 1);
    $delay = 1 if $delay < 1;
    $state->checkpoint($self->_update($ident, 'RETRY',
        Payload     => $serialized,
        StepOptions => { NextAttemptDelaySeconds => $delay + 0 },
    ));
    $state->suspend("wait_for_condition $positional will retry in $delay seconds");
}

#### map and parallel

sub map { ## no critic (ProhibitBuiltinHomonyms)
    my $self = shift;
    my $name;
    if (@_ && (!defined $_[0] || !ref $_[0])) {
        $name = shift;
    }
    my ($items, $func, $config) = @_;
    croak 'map: an array reference of items is required' unless ref $items eq 'ARRAY';
    croak 'map: a code reference is required' unless ref $func eq 'CODE';
    $config //= {};
    croak 'map: config must be a hash reference' unless ref $config eq 'HASH';
    $name //= $config->{name};

    my $namer = $config->{item_namer};
    my @branches;
    for my $i (0..$#$items) {
        my $item = $items->[$i];
        push @branches, {
            name => $namer ? $namer->($item, $i) : undef,
            code => sub { $func->($_[0], $item, $i, $items) },
        };
    }
    return $self->_run_batch($name, \@branches, $config, 'Map', 'MapIteration');
}

sub parallel {
    my $self = shift;
    my $name;
    if (@_ && (!defined $_[0] || !ref $_[0])) {
        $name = shift;
    }
    my ($functions, $config) = @_;
    croak 'parallel: an array reference of branches is required' unless ref $functions eq 'ARRAY';
    $config //= {};
    croak 'parallel: config must be a hash reference' unless ref $config eq 'HASH';
    $name //= $config->{name};

    my @branches;
    for my $f (@$functions) {
        if (ref $f eq 'CODE') {
            push @branches, { code => $f };
        } elsif (ref $f eq 'HASH' && ref($f->{code} // $f->{func}) eq 'CODE') {
            push @branches, { name => $f->{name}, code => $f->{code} // $f->{func} };
        } else {
            croak 'parallel: each branch must be a code reference or a hash reference { name => ..., code => ... }';
        }
    }
    return $self->_run_batch($name, \@branches, $config, 'Parallel', 'ParallelBranch');
}

# Branches run one by one, because perl has no threads.
# If a branch suspends, the following branches keep running, so that each branch reaches its own blocking point.
sub _run_batch {
    my ($self, $name, $branches, $config, $top_sub_type, $item_sub_type) = @_;
    my $completion = $config->{completion_config} // {};
    croak 'completion_config must be a hash reference' unless ref $completion eq 'HASH';
    my $item_serdes = $SERDES->coerce($config->{item_serdes}, $SERDES->json);
    my $batch_serdes = AWS::Lambda::DurableExecution::BatchResult->serdes(
        $SERDES->coerce($config->{serdes}, $SERDES->json),
    );
    my $total = scalar @$branches;
    my $state = $self->{state};

    my $body = sub {
        my $ctx = shift;
        # The statuses of the branches when the batch completed in the first execution.
        # The batch follows them in replay, so that it reproduces the same result.
        my $recorded = _recorded_batch_statuses($state, $ctx->{parent_id});
        my @items;
        my ($succeeded, $failed) = (0, 0);
        my $suspension;
        for my $i (0..$#$branches) {
            if ($recorded) {
                my $status = $recorded->[$i];
                last unless defined $status; # the branch didn't start in the first execution.
                if ($status eq 'STARTED') {
                    # The branch didn't complete before the batch completed.
                    # Skip it so that it doesn't checkpoint after the batch completed.
                    $ctx->_next_id; # keep the positional ids of the following branches.
                    push @items, { index => $i, status => 'STARTED' };
                    next;
                }
            } else {
                last if _batch_is_complete($completion, $total, $succeeded, $failed);
            }
            my $branch = $branches->[$i];
            my ($ok, $result, $error);
            {
                local $@;
                $ok = eval {
                    $result = $ctx->_run_child($branch->{name}, $branch->{code}, { serdes => $item_serdes }, $item_sub_type);
                    1;
                };
                $error = $@;
            }
            if ($ok) {
                push @items, { index => $i, status => 'SUCCEEDED', result => $result };
                $succeeded++;
            } elsif (_is_suspend($error)) {
                die $error if $state->is_token_revoked;
                # keep running other branches.
                push @items, { index => $i, status => 'STARTED' };
                $suspension //= $error;
                $state->clear_suspension;
            } elsif (_is_control_error($error)) {
                die $error;
            } else {
                push @items, { index => $i, status => 'FAILED', error => $ERROR->error_object_from($error) };
                $failed++;
            }
            if ($recorded && $items[-1]{status} ne $recorded->[$i]) {
                AWS::Lambda::DurableExecution::Error::NonDeterministic->throw(
                    message => "Non-deterministic batch result at index $i: "
                        . "checkpoint='$recorded->[$i]' current='$items[-1]{status}'",
                );
            }
        }

        if ($recorded && grep { defined } @{$recorded}[$total .. $#$recorded]) {
            # The first execution ran more branches than the current batch has.
            AWS::Lambda::DurableExecution::Error::NonDeterministic->throw(
                message => sprintf("Non-deterministic batch: the checkpoint has %d branches, but the current batch has %d branches",
                    scalar(grep { defined } @$recorded), $total),
            );
        }

        my $criteria_met = _batch_is_complete($completion, $total, $succeeded, $failed);
        if ($suspension && !$criteria_met) {
            $state->suspend($suspension->message);
        }
        return AWS::Lambda::DurableExecution::BatchResult->new(
            all               => \@items,
            completion_reason => _batch_reason($completion, $total, $succeeded, $failed),
        );
    };

    return $self->_run_child($name, $body, {
        serdes            => $batch_serdes,
        summary_generator => sub { $_[0]->summary },
    }, $top_sub_type);
}

sub _recorded_batch_statuses {
    my ($state, $id) = @_;
    return undef unless defined $id;
    my $op = $state->get_operation($id) or return undef;
    return undef unless ($op->{Status} // '') eq 'SUCCEEDED';
    my $details = $op->{ContextDetails} || {};
    return undef unless $details->{ReplayChildren} && defined $details->{Result};
    my $summary = eval { JSON::XS->new->decode($details->{Result}) };
    return undef unless ref $summary eq 'HASH' && ref $summary->{statuses} eq 'ARRAY';
    return $summary->{statuses};
}

sub _batch_tolerance_exceeded {
    my ($completion, $total, $failed) = @_;
    if (defined(my $count = $completion->{tolerated_failure_count})) {
        return 1 if $failed > $count;
    }
    if (defined(my $percentage = $completion->{tolerated_failure_percentage})) {
        return 1 if $total > 0 && $failed / $total * 100 > $percentage;
    }
    return 0;
}

sub _batch_is_complete {
    my ($completion, $total, $succeeded, $failed) = @_;
    return 1 if $succeeded + $failed >= $total;
    return 1 if _batch_tolerance_exceeded($completion, $total, $failed);
    if (defined(my $min = $completion->{min_successful})) {
        return 1 if $succeeded >= $min;
    }
    return 0;
}

sub _batch_reason {
    my ($completion, $total, $succeeded, $failed) = @_;
    return 'FAILURE_TOLERANCE_EXCEEDED' if _batch_tolerance_exceeded($completion, $total, $failed);
    return 'ALL_COMPLETED' if $succeeded + $failed >= $total;
    if (defined(my $min = $completion->{min_successful})) {
        return 'MIN_SUCCESSFUL_REACHED' if $succeeded >= $min;
    }
    return 'ALL_COMPLETED';
}

package AWS::Lambda::DurableExecution::StepContext;

sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}

sub attempt        { $_[0]->{attempt} }
sub operation_id   { $_[0]->{operation_id} }
sub name           { $_[0]->{name} }
sub lambda_context { $_[0]->{lambda_context} }

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Context - The context of durable executions.

=head1 SYNOPSIS

    use AWS::Lambda::DurableExecution;

    my $workflow = durable_execution(sub {
        my ($event, $ctx) = @_;
        # $ctx is an instance of AWS::Lambda::DurableExecution::Context
        my $order = $ctx->step('create-order', sub { create_order($event) });
        $ctx->wait('cool-down', { minutes => 5 });
        return $order;
    });
    
    sub handle { $workflow->(@_) }

=head1 DESCRIPTION

The durable operations checkpoint their results.
When the function is re-invoked, completed operations return the checkpointed results without running again.

The code between operations must be deterministic.
Put any non-deterministic code (reading the clock, generating random values, calling external APIs) inside a step.

=head1 METHODS

=head2 step([$name,] $code [, \%config])

Runs C<$code> and checkpoints the result.
C<$code> receives an L<AWS::Lambda::DurableExecution::StepContext> that has C<attempt>, C<operation_id>, C<name>, and C<lambda_context>.

    my $user = $ctx->step('fetch-user', sub {
        my $step_ctx = shift;
        return fetch_user($event->{user_id});
    }, {
        retry_strategy => create_retry_strategy(max_attempts => 3),
        semantics      => 'at-least-once', # or 'at-most-once'
    });

If C<$code> dies, the step is retried according to C<retry_strategy> (default: C<retry_default> in L<AWS::Lambda::DurableExecution::Retry>).
Retries happen in later invocations, so the function doesn't consume compute time while it waits.
When the retry strategy gives up, the step dies with L<AWS::Lambda::DurableExecution::Error::Step|AWS::Lambda::DurableExecution::Error>.

The C<semantics> option is C<at-least-once> (default) or C<at-most-once>.
An C<at-most-once> step checkpoints its start before running, and never runs the same attempt twice.

The C<serdes> option replaces the serializer of the result. See L<AWS::Lambda::DurableExecution::Serdes>.

=head2 wait([$name,] $duration)

Suspends the execution for C<$duration>.
C<$duration> is seconds or a hash reference like C<< { days => 1, hours => 2, minutes => 3, seconds => 4 } >>.

    $ctx->wait(10);
    $ctx->wait('wait-for-a-day', { days => 1 });

=head2 create_callback([$name] [, \%config])

Creates a callback and returns an L<AWS::Lambda::DurableExecution::Callback>.
Send its C<callback_id> to an external system, and the external system completes the callback with
the C<SendDurableExecutionCallbackSuccess> or C<SendDurableExecutionCallbackFailure> API.
C<< $callback->result >> suspends the execution until the callback completes.

    my $callback = $ctx->create_callback('approval', { timeout => 3600 });
    $ctx->step('send-email', sub { send_approval_email($callback->callback_id) });
    my $result = $callback->result; # the raw string that the external system sent

The C<timeout> and C<heartbeat_timeout> options are in seconds. Zero disables the timeout.
The result is the raw string by default. Set C<< serdes => AWS::Lambda::DurableExecution::Serdes->json >> to decode JSON.

=head2 wait_for_callback([$name,] $submitter [, \%config])

Creates a callback, runs C<$submitter> in a step with the callback id, and waits for the result.

    my $result = $ctx->wait_for_callback('approval', sub {
        my ($callback_id, $step_ctx) = @_;
        send_approval_email($callback_id);
    }, { timeout => 3600 });

=head2 invoke($function_name, $payload [, \%config])

Invokes another durable function and waits for the result.
The C<name>, C<tenant_id>, C<payload_serdes> and C<result_serdes> options are available.

    my $result = $ctx->invoke('arn:aws:lambda:us-east-1:123456789012:function:other:live', { foo => 1 }, {
        name => 'call-other',
    });

=head2 run_in_child_context([$name,] $code [, \%config])

Runs C<$code> in a child context. C<$code> receives the child context.
The operations in the child context are grouped, and the result of the child context is checkpointed.

    my $result = $ctx->run_in_child_context('process', sub {
        my $child = shift;
        my $a = $child->step(sub { ... });
        my $b = $child->step(sub { ... });
        return $a + $b;
    });

=head2 map([$name,] \@items, $code [, \%config])

Runs C<$code> for each item in its own child context, and returns an L<AWS::Lambda::DurableExecution::BatchResult>.
C<$code> receives C<($child_context, $item, $index, \@items)>.

    my $batch = $ctx->map('process-items', \@items, sub {
        my ($child, $item, $index) = @_;
        return $child->step(sub { process($item) });
    }, {
        completion_config => { tolerated_failure_count => 1 },
    });
    my @results = $batch->get_results;

The items run one by one, because perl has no threads.
If an item suspends, the following items keep running until they suspend.

The C<completion_config> option is a hash reference that has C<min_successful>, C<tolerated_failure_count> and C<tolerated_failure_percentage>.
The C<item_namer> option is a code reference that receives C<($item, $index)> and returns the name of the child context.

=head2 parallel([$name,] \@branches [, \%config])

Runs the branches, and returns an L<AWS::Lambda::DurableExecution::BatchResult>.
Each branch is a code reference that receives the child context, or a hash reference C<< { name => $name, code => $code } >>.

    my $batch = $ctx->parallel([
        sub { my $child = shift; $child->step(sub { fetch_a() }) },
        { name => 'b', code => sub { my $child = shift; $child->step(sub { fetch_b() }) } },
    ]);

=head2 wait_for_condition([$name,] $check, \%config)

Polls C<$check> until the wait strategy decides to stop.
C<$check> receives the current state and returns the new state.
The C<initial_state> and C<wait_strategy> options are required.
See C<create_wait_strategy> in L<AWS::Lambda::DurableExecution::Retry>.

=head2 lambda_context

Returns the L<AWS::Lambda::Context> of the current invocation.

=head2 durable_execution_arn

Returns the ARN of the durable execution.

=head2 is_replaying

Returns true while the execution is replaying operations completed in prior invocations.
It is useful to suppress duplicated logs.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
