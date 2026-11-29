package AWS::Lambda::DurableExecution;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use Encode ();
use JSON::XS ();
use Scalar::Util qw(blessed);
use Exporter 'import';
use AWS::Lambda::DurableExecution::Error;
use AWS::Lambda::DurableExecution::State;
use AWS::Lambda::DurableExecution::Context;

our @EXPORT = ('durable_execution');

# 6MB minus 50 bytes for the envelope.
our $RESPONSE_SIZE_LIMIT = 6 * 1024 * 1024 - 50;

my $JSON = JSON::XS->new->allow_nonref->canonical;
my $client_cache;

sub _default_client {
    require AWS::Lambda::DurableExecution::Client;
    return $client_cache //= AWS::Lambda::DurableExecution::Client->new;
}

# durable_execution(\&handler, %options) wraps the handler into a Lambda handler.
sub durable_execution {
    my ($func, %opts) = @_;
    croak 'durable_execution: a code reference is required' unless ref $func eq 'CODE';
    return sub {
        my ($payload, $lambda_context) = @_;
        return run($func, $payload, $lambda_context, %opts);
    };
}

sub run {
    my ($func, $payload, $lambda_context, %opts) = @_;

    if (ref $payload ne 'HASH' || !defined $payload->{DurableExecutionArn} || !defined $payload->{CheckpointToken}) {
        AWS::Lambda::DurableExecution::Error::Execution->throw(
            message => 'Unexpected payload provided to start the durable execution. '
                . 'Check your resource configurations to confirm the durability is set.',
        );
    }

    my $client = $opts{client} // _default_client();
    my $state = AWS::Lambda::DurableExecution::State->new(
        durable_execution_arn => $payload->{DurableExecutionArn},
        checkpoint_token      => $payload->{CheckpointToken},
        client                => $client,
        updated_operation_ids => $payload->{UpdatedOperationIds},
    );

    my $output = _catch(sub {
        $state->load($payload->{InitialExecutionState});

        my $input = {};
        my $raw_input = $state->input_payload;
        if (defined $raw_input && $raw_input =~ /\S/) {
            $input = $JSON->decode($raw_input);
        }

        my $ctx = AWS::Lambda::DurableExecution::Context->new(
            state          => $state,
            lambda_context => $lambda_context,
        );
        my $result = $func->($input, $ctx);

        # The handler may catch the errors of checkpointing. The invocation fails anyway.
        if (defined(my $fatal = $state->fatal_error)) {
            die $fatal;
        }

        # The handler may catch the suspension. The execution is suspended anyway.
        return _pending() if $state->is_suspended;

        # send the checkpoints that are not sent yet.
        $state->flush;

        my $serialized = $JSON->encode($result);
        if (_response_size({ Status => 'SUCCEEDED', Result => $serialized }) > $RESPONSE_SIZE_LIMIT) {
            # The result is too large for the response. Checkpoint it instead.
            $state->checkpoint({
                Id      => $state->execution_operation_id,
                Type    => 'EXECUTION',
                Action  => 'SUCCEED',
                Payload => $serialized,
            });
            return { Status => 'SUCCEEDED', Result => '' };
        }
        return { Status => 'SUCCEEDED', Result => $serialized };
    }, sub {
        my $error = shift;
        # The handler may catch and wrap the errors of checkpointing.
        $error = $state->fatal_error if defined $state->fatal_error;
        return _pending() if $state->is_suspended || $state->is_token_revoked;
        if (blessed $error && $error->isa('AWS::Lambda::DurableExecution::Suspend')) {
            return _pending();
        }
        if (blessed $error && $error->isa('AWS::Lambda::DurableExecution::Error::Invocation')) {
            # Lambda retries the invocation.
            die $error if $error->is_retryable;
            return _failed($error);
        }

        print STDERR "$error";
        print STDERR "\n" unless "$error" =~ /\n\z/;
        my $out = _failed($error);
        if (_response_size($out) > $RESPONSE_SIZE_LIMIT) {
            return _catch(sub {
                $state->checkpoint({
                    Id     => $state->execution_operation_id,
                    Type   => 'EXECUTION',
                    Action => 'FAIL',
                    Error  => _bound_error_object($out->{Error}),
                });
                return { Status => 'FAILED' };
            }, sub {
                my $error = shift;
                return _pending() if $state->is_token_revoked;
                if (blessed $error && $error->isa('AWS::Lambda::DurableExecution::Error::Invocation')) {
                    die $error if $error->is_retryable;
                    return _failed($error);
                }
                die $error;
            });
        }
        return $out;
    });

    if ($output->{Status} eq 'PENDING') {
        # best effort to send the checkpoints that are not sent yet.
        local $@;
        eval { $state->flush; 1 } or do {
            my $error = $@;
            if (blessed $error && $error->isa('AWS::Lambda::DurableExecution::Error::Invocation')) {
                die $error if $error->is_retryable;
                return _failed($error);
            }
        };
    }
    return $output;
}

sub _catch {
    my ($try, $catch) = @_;
    my ($ok, $result, $error);
    {
        local $@;
        $ok = eval { $result = $try->(); 1 };
        $error = $@;
    }
    return $ok ? $result : $catch->($error);
}

# The size of the response that the bootstrap sends to the runtime API.
my $RESPONSE_JSON = JSON::XS->new->utf8;
sub _response_size {
    my $response = shift;
    return length $RESPONSE_JSON->encode($response);
}

# The service limits the size of the error fields in a checkpoint.
our $ERROR_FIELD_SIZE_LIMIT = 64 * 1024;

sub _bound_error_object {
    my $error = shift;
    my %bounded = %$error;
    for my $key (qw(ErrorType ErrorMessage ErrorData)) {
        $bounded{$key} = _truncate("$bounded{$key}", $ERROR_FIELD_SIZE_LIMIT) if defined $bounded{$key};
    }
    if (defined $bounded{StackTrace} && !ref $bounded{StackTrace}) {
        $bounded{StackTrace} = [ _truncate($bounded{StackTrace}, $ERROR_FIELD_SIZE_LIMIT) ];
    } elsif (ref $bounded{StackTrace} eq 'ARRAY') {
        my @trace;
        my $size = 0;
        for my $line (@{ $bounded{StackTrace} }) {
            $size += length(Encode::encode_utf8("@{[ $line // '' ]}"));
            last if $size > $ERROR_FIELD_SIZE_LIMIT;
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

sub _pending {
    return { Status => 'PENDING' };
}

sub _failed {
    my $error = shift;
    return {
        Status => 'FAILED',
        Error  => AWS::Lambda::DurableExecution::Error->error_object_from($error),
    };
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution - AWS Lambda durable functions in Perl.

=head1 SYNOPSIS

Save the following script as C<handler.pl>, and set the handler to C<handler.handle>.

    use utf8;
    use warnings;
    use strict;
    use AWS::Lambda::DurableExecution;

    my $workflow = durable_execution(sub {
        my ($event, $ctx) = @_;

        # steps checkpoint their results. They don't run again on replay.
        my $order = $ctx->step('create-order', sub {
            return create_order($event->{items});
        });

        # suspend the execution without consuming compute time.
        $ctx->wait('wait-for-shipping', { hours => 1 });

        # wait for an external system to send the result.
        my $approval = $ctx->wait_for_callback('approval', sub {
            my ($callback_id) = @_;
            send_approval_request($order, $callback_id);
        }, { timeout => 24 * 60 * 60 });

        return { order_id => $order->{id}, approval => $approval };
    });
    
    sub handle { $workflow->(@_) }

    1;

=head1 DESCRIPTION

L<AWS Lambda durable functions|https://docs.aws.amazon.com/lambda/latest/dg/durable-functions.html>
let you build multi-step workflows that run up to one year.
Durable functions checkpoint the progress, suspend the execution while waiting, and replay from the checkpoints when they are re-invoked.

C<durable_execution> wraps your workflow into a Lambda handler.
The workflow receives the input event and an L<AWS::Lambda::DurableExecution::Context>.
See L<AWS::Lambda::DurableExecution::Context> for the available operations:
C<step>, C<wait>, C<create_callback>, C<wait_for_callback>, C<invoke>, C<run_in_child_context>,
C<map>, C<parallel> and C<wait_for_condition>.

=head2 Determinism

Durable functions replay the workflow from the beginning on every invocation.
Completed operations return the checkpointed results without running again.
So the code outside operations must be deterministic.
Put any non-deterministic code (reading the clock, generating random values, calling external APIs) inside a step.

=head2 Requirements

The execution role needs the C<lambda:CheckpointDurableExecution> and C<lambda:GetDurableExecutionState> permissions
(the C<AWSLambdaBasicDurableExecutionRolePolicy> managed policy has them).
The function must be created with the durable configuration.

Durable functions require a qualified function ARN (a version or an alias) to invoke.

=head1 FUNCTIONS

=head2 durable_execution(\&workflow, %options)

Returns a Lambda handler. The following options are available.

=over

=item client

A client of the durable execution APIs. The default is L<AWS::Lambda::DurableExecution::Client>.

=back

=head1 SEE ALSO

=over

=item L<AWS Lambda durable functions|https://docs.aws.amazon.com/lambda/latest/dg/durable-functions.html>

=item L<AWS Durable Execution SDK Developer Guide|https://docs.aws.amazon.com/durable-execution/>

=back

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
