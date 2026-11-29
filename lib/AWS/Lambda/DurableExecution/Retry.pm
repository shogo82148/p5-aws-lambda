package AWS::Lambda::DurableExecution::Retry;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use POSIX qw(ceil);
use Scalar::Util qw(blessed);
use Exporter 'import';
use AWS::Lambda::DurableExecution::Error;

our @EXPORT_OK = qw(
    create_retry_strategy
    create_wait_strategy
    retry_none
    retry_default
    retry_transient
    retry_resource_availability
    retry_critical
);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

sub _apply_jitter {
    my ($jitter, $delay) = @_;
    return $delay if $jitter eq 'none';
    return $delay / 2 + rand($delay / 2) if $jitter eq 'half';
    return rand($delay) if $jitter eq 'full';
    croak "unknown jitter strategy: $jitter";
}

sub _finalize_delay {
    my ($jitter, $delay) = @_;
    my $d = ceil(_apply_jitter($jitter, $delay));
    return $d < 1 ? 1 : $d;
}

sub _is_retryable_error {
    my ($error, $patterns, $types) = @_;
    my $message = "$error";
    for my $p (@$patterns) {
        if (ref $p eq 'Regexp') {
            return 1 if $message =~ $p;
        } else {
            return 1 if index($message, $p) >= 0;
        }
    }
    if (blessed $error) {
        for my $t (@$types) {
            return 1 if $error->isa($t);
        }
    }
    return 0;
}

# create_retry_strategy(%config) returns a retry strategy.
# A retry strategy is a code reference that receives the error and the number of attempts made,
# and returns a hash reference { should_retry => BOOL, delay => SECONDS }.
sub create_retry_strategy {
    my %config = @_ == 1 && ref $_[0] eq 'HASH' ? %{$_[0]} : @_;
    my $max_attempts  = $config{max_attempts}  // 3;
    my $initial_delay = $config{initial_delay} // 5;
    my $max_delay     = $config{max_delay}     // 300;
    my $backoff_rate  = $config{backoff_rate}  // 2;
    my $jitter        = $config{jitter}        // 'full';
    my $errors        = $config{retryable_errors};
    my $error_types   = $config{retryable_error_types};
    # retry any error by default
    if (!defined $errors && !defined $error_types) {
        $errors = [qr/.*/s];
    }
    $errors //= [];
    $error_types //= [];
    _apply_jitter($jitter, 1); # validate the jitter strategy

    return sub {
        my ($error, $attempts_made) = @_;
        return { should_retry => 0 } if $attempts_made >= $max_attempts;
        return { should_retry => 0 } unless _is_retryable_error($error, $errors, $error_types);
        my $delay = $initial_delay * ($backoff_rate ** ($attempts_made - 1));
        $delay = $max_delay if $delay > $max_delay;
        return {
            should_retry => 1,
            delay        => _finalize_delay($jitter, $delay),
        };
    };
}

# No retries.
sub retry_none {
    return create_retry_strategy(max_attempts => 1);
}

# The default retry strategy, that is used if no retry strategy is configured.
sub retry_default {
    return create_retry_strategy(
        max_attempts  => 6,
        initial_delay => 5,
        max_delay     => 60,
        backoff_rate  => 2,
        jitter        => 'full',
    );
}

# Quick retries for transient errors.
sub retry_transient {
    return create_retry_strategy(
        max_attempts => 3,
        backoff_rate => 2,
        jitter       => 'half',
    );
}

# Longer retries for resource availability.
sub retry_resource_availability {
    return create_retry_strategy(
        max_attempts  => 5,
        initial_delay => 5,
        max_delay     => 300,
        backoff_rate  => 2,
    );
}

# Aggressive retries for critical operations.
sub retry_critical {
    return create_retry_strategy(
        max_attempts  => 10,
        initial_delay => 1,
        max_delay     => 60,
        backoff_rate  => 1.5,
        jitter        => 'none',
    );
}

# create_wait_strategy(%config) returns a wait strategy for wait_for_condition.
# A wait strategy is a code reference that receives the current state and the number of attempts made,
# and returns a hash reference { should_continue => BOOL, delay => SECONDS }.
sub create_wait_strategy {
    my %config = @_ == 1 && ref $_[0] eq 'HASH' ? %{$_[0]} : @_;
    my $should_continue = $config{should_continue_polling}
        // croak 'should_continue_polling is required';
    my $max_attempts  = $config{max_attempts}  // 60;
    my $initial_delay = $config{initial_delay} // 5;
    my $max_delay     = $config{max_delay}     // 300;
    my $backoff_rate  = $config{backoff_rate}  // 1.5;
    my $jitter        = $config{jitter}        // 'full';
    _apply_jitter($jitter, 1); # validate the jitter strategy

    return sub {
        my ($state, $attempts_made) = @_;
        return { should_continue => 0 } unless $should_continue->($state);
        if ($attempts_made >= $max_attempts) {
            AWS::Lambda::DurableExecution::Error::WaitForCondition->throw(
                message => "wait_for_condition exhausted $max_attempts attempts",
            );
        }
        my $delay = $initial_delay * ($backoff_rate ** ($attempts_made - 1));
        $delay = $max_delay if $delay > $max_delay;
        return {
            should_continue => 1,
            delay           => _finalize_delay($jitter, $delay),
        };
    };
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Retry - Retry strategies for durable operations.

=head1 SYNOPSIS

    use AWS::Lambda::DurableExecution::Retry qw(create_retry_strategy create_wait_strategy);

    my $result = $ctx->step('call-api', sub {
        call_external_api();
    }, {
        retry_strategy => create_retry_strategy(
            max_attempts     => 5,
            initial_delay    => 2,       # seconds
            max_delay        => 60,      # seconds
            backoff_rate     => 2,
            jitter           => 'full',  # 'full', 'half' or 'none'
            retryable_errors => [qr/timeout/i],
        ),
    });

    my $status = $ctx->wait_for_condition('wait-for-job', sub {
        my ($state, $check_ctx) = @_;
        return get_job_status($state->{job_id});
    }, {
        initial_state => { job_id => $job_id },
        wait_strategy => create_wait_strategy(
            should_continue_polling => sub { $_[0]->{status} ne 'DONE' },
            initial_delay           => 5,
            max_attempts            => 60,
        ),
    });

=head1 DESCRIPTION

A retry strategy is a code reference that receives the error and the number of attempts made.
It returns a hash reference with C<should_retry> and C<delay> (seconds).

    my $strategy = sub {
        my ($error, $attempts_made) = @_;
        return { should_retry => 0 } if $attempts_made >= 3;
        return { should_retry => 1, delay => 10 };
    };

=head1 FUNCTIONS

=head2 create_retry_strategy(%config)

Creates an exponential backoff retry strategy.
C<max_attempts> (default 3), C<initial_delay> (default 5), C<max_delay> (default 300),
C<backoff_rate> (default 2), C<jitter> (default C<full>),
C<retryable_errors> (a list of strings or regular expressions that match error messages) and
C<retryable_error_types> (a list of class names) are available.
It retries any error if neither C<retryable_errors> nor C<retryable_error_types> is set.

=head2 retry_none, retry_default, retry_transient, retry_resource_availability, retry_critical

Preset retry strategies. C<retry_default> is used if a step has no retry strategy.

=head2 create_wait_strategy(%config)

Creates a wait strategy for C<wait_for_condition>.
C<should_continue_polling> (required), C<max_attempts> (default 60), C<initial_delay> (default 5),
C<max_delay> (default 300), C<backoff_rate> (default 1.5) and C<jitter> (default C<full>) are available.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
