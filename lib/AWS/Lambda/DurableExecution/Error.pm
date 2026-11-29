package AWS::Lambda::DurableExecution::Error;
use 5.026000;
use utf8;
use strict;
use Encode ();
use warnings;
use Scalar::Util qw(blessed);

use overload
    '""'     => sub { $_[0]->message },
    'bool'   => sub { 1 },
    fallback => 1;

sub new {
    my $proto = shift;
    my $class = ref $proto || $proto;
    my %args = @_ == 1 && ref $_[0] eq 'HASH' ? %{$_[0]} : @_;
    $args{message} //= '';
    return bless \%args, $class;
}

sub throw {
    my $class = shift;
    die $class->new(@_);
}

sub message     { $_[0]->{message} }
sub error_type  { $_[0]->{error_type} }
sub error_data  { $_[0]->{error_data} }
sub stack_trace { $_[0]->{stack_trace} }

# Whether the invocation should be retried by Lambda.
sub is_retryable { 0 }

# Build an ErrorObject of the durable execution APIs.
sub to_error_object {
    my $self = shift;
    my $obj = {
        ErrorType    => ref $self,
        ErrorMessage => $self->message,
    };
    $obj->{ErrorData} = $self->error_data if defined $self->error_data;
    $obj->{StackTrace} = $self->stack_trace if defined $self->stack_trace;
    return $obj;
}

# The service limits the size of the error fields in a checkpoint.
our $FIELD_SIZE_LIMIT = 64 * 1024;

# Truncate the large fields of an ErrorObject. Small errors are unchanged.
sub bound_error_object {
    my ($class, $error) = @_;
    my %bounded = %$error;
    for my $key (qw(ErrorType ErrorMessage ErrorData)) {
        $bounded{$key} = _truncate("$bounded{$key}", $FIELD_SIZE_LIMIT) if defined $bounded{$key};
    }
    if (defined $bounded{StackTrace} && !ref $bounded{StackTrace}) {
        $bounded{StackTrace} = [ _truncate($bounded{StackTrace}, $FIELD_SIZE_LIMIT) ];
    } elsif (ref $bounded{StackTrace} eq 'ARRAY') {
        my @trace;
        my $size = 0;
        for my $line (@{ $bounded{StackTrace} }) {
            $size += length(Encode::encode_utf8("@{[ $line // '' ]}"));
            last if $size > $FIELD_SIZE_LIMIT;
            push @trace, $line;
        }
        $bounded{StackTrace} = \@trace;
    }
    return \%bounded;
}

sub _truncate {
    my ($str, $limit) = @_;
    my $suffix = '...(truncated)';
    my $bytes = Encode::encode_utf8($str);
    return $str if length $bytes <= $limit;
    $bytes = substr $bytes, 0, $limit - length $suffix;
    # drop the incomplete character at the end.
    my $s = Encode::decode('UTF-8', $bytes, Encode::FB_QUIET);
    return $s . $suffix;
}

# Build an operation error from an ErrorObject.
# error_type keeps the type of the original error.
sub from_error_object {
    my ($class, $obj) = @_;
    $obj //= {};
    return $class->new(
        message     => $obj->{ErrorMessage} // '',
        error_type  => $obj->{ErrorType},
        error_data  => $obj->{ErrorData},
        stack_trace => $obj->{StackTrace},
    );
}

# Convert any perl error into an ErrorObject.
sub error_object_from {
    my ($class, $error) = @_;
    if (blessed($error) && $error->can('to_error_object')) {
        return $error->to_error_object;
    }
    my $type = blessed($error) // 'Error';
    my $message = "$error";
    chomp $message;
    return {
        ErrorType    => "$type",
        ErrorMessage => $message,
    };
}

# The base class of errors of durable operations.
# The error_type is the type of the error that the user function raised.
package AWS::Lambda::DurableExecution::Error::Step;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::StepInterrupted;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::Callback;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::Invoke;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::ChildContext;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::WaitForCondition;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

package AWS::Lambda::DurableExecution::Error::Validation;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

# The execution can't continue. It fails without retrying.
package AWS::Lambda::DurableExecution::Error::Execution;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

# The code doesn't match the checkpointed history.
package AWS::Lambda::DurableExecution::Error::NonDeterministic;
our @ISA = ('AWS::Lambda::DurableExecution::Error::Execution');

sub operation_id { $_[0]->{operation_id} }

# The invocation failed. Lambda retries the invocation if it is retryable.
package AWS::Lambda::DurableExecution::Error::Invocation;
our @ISA = ('AWS::Lambda::DurableExecution::Error');

sub status_code { $_[0]->{status_code} }
sub error_code  { $_[0]->{error_code} }
sub is_retryable { $_[0]->{retryable} // 1 }

package AWS::Lambda::DurableExecution::Error::Checkpoint;
our @ISA = ('AWS::Lambda::DurableExecution::Error::Invocation');

package AWS::Lambda::DurableExecution::Error::GetExecutionState;
our @ISA = ('AWS::Lambda::DurableExecution::Error::Invocation');

# An internal signal that suspends the execution.
# It is not a subclass of AWS::Lambda::DurableExecution::Error,
# so catching operation errors doesn't catch it.
package AWS::Lambda::DurableExecution::Suspend;

use overload
    '""'     => sub { "durable execution is suspended: " . ($_[0]->{message} // '') },
    'bool'   => sub { 1 },
    fallback => 1;

sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}

sub throw {
    my $class = shift;
    die $class->new(@_);
}

sub message { $_[0]->{message} }

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Error - Errors of durable operations.

=head1 SYNOPSIS

    use Try::Tiny;
    use Scalar::Util qw(blessed);

    try {
        $ctx->step('charge', sub { charge_credit_card() });
    } catch {
        my $err = $_;
        if (blessed $err && $err->isa('AWS::Lambda::DurableExecution::Error::Step')) {
            # error_type is the type of the error that the step raised.
            warn "step failed: " . $err->error_type . ": " . $err->message;
        }
        die $err;
    };

=head1 DESCRIPTION

Durable operations raise these errors when they fail.
The errors are reconstructed from the checkpointed state, so replays raise exactly the same errors.

=over

=item AWS::Lambda::DurableExecution::Error::Step

A step failed and its retry strategy gave up.

=item AWS::Lambda::DurableExecution::Error::StepInterrupted

An at-most-once step was interrupted.

=item AWS::Lambda::DurableExecution::Error::Callback

A callback failed or timed out.

=item AWS::Lambda::DurableExecution::Error::Invoke

A chained invocation failed, timed out, or stopped.

=item AWS::Lambda::DurableExecution::Error::ChildContext

A child context failed.

=item AWS::Lambda::DurableExecution::Error::WaitForCondition

A C<wait_for_condition> operation failed.

=item AWS::Lambda::DurableExecution::Error::NonDeterministic

The code doesn't match the checkpointed history. The execution fails without retrying.

=back

Each error has the following methods.

=over

=item message

The error message.

=item error_type

The type of the original error.

=item error_data

The data of the original error.

=back

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
