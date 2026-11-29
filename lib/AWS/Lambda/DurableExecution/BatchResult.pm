package AWS::Lambda::DurableExecution::BatchResult;
use 5.026000;
use utf8;
use strict;
use warnings;
use JSON::XS ();
use AWS::Lambda::DurableExecution::Error;
use AWS::Lambda::DurableExecution::Serdes;

sub new {
    my ($class, %args) = @_;
    return bless {
        all               => $args{all} // [],
        completion_reason => $args{completion_reason} // 'ALL_COMPLETED',
    }, $class;
}

# a list of hash references { index => $i, status => 'SUCCEEDED'|'FAILED'|'STARTED', result => ..., error => {...} }
sub all {
    my $self = shift;
    return @{ $self->{all} };
}

sub completion_reason { $_[0]->{completion_reason} }

sub succeeded { grep { $_->{status} eq 'SUCCEEDED' } $_[0]->all }
sub failed    { grep { $_->{status} eq 'FAILED' }    $_[0]->all }
sub started   { grep { $_->{status} eq 'STARTED' }   $_[0]->all }

sub get_results {
    my $self = shift;
    return map { $_->{result} } $self->succeeded;
}

sub get_errors {
    my $self = shift;
    return map {
        AWS::Lambda::DurableExecution::Error::ChildContext->from_error_object($_->{error})
    } $self->failed;
}

sub success_count { scalar(my @x = $_[0]->succeeded) }
sub failure_count { scalar(my @x = $_[0]->failed) }
sub started_count { scalar(my @x = $_[0]->started) }
sub total_count   { scalar @{ $_[0]->{all} } }
sub has_failure   { $_[0]->failure_count > 0 }

# Dies with the error of the first failed item.
sub throw_if_error {
    my $self = shift;
    my ($first) = $self->failed or return;
    die AWS::Lambda::DurableExecution::Error::ChildContext->from_error_object(
        $first->{error} // { ErrorMessage => "Batch item $first->{index} failed" },
    );
}

sub to_hash {
    my $self = shift;
    return {
        all              => $self->{all},
        completionReason => $self->{completion_reason},
    };
}

sub from_hash {
    my ($class, $data) = @_;
    return $class->new(
        all               => $data->{all},
        completion_reason => $data->{completionReason},
    );
}

# The summary of the result, that is checkpointed when the result is too large.
sub summary {
    my $self = shift;
    my $json = JSON::XS->new->canonical;
    # The status of each branch. The replay of the batch follows them.
    my @statuses;
    $statuses[ $_->{index} ] = $_->{status} for @{ $self->{all} };
    return $json->encode({
        statuses         => \@statuses,
        type             => 'BatchResult',
        completionReason => $self->{completion_reason},
        totalCount       => $self->total_count,
        successCount     => $self->success_count,
        failureCount     => $self->failure_count,
        startedCount     => $self->started_count,
    });
}

# Wrap the serdes of hash references into the serdes of batch results.
sub serdes {
    my ($class, $serdes) = @_;
    return AWS::Lambda::DurableExecution::Serdes->new(
        serialize   => sub { $serdes->serialize($_[0]->to_hash) },
        deserialize => sub { $class->from_hash($serdes->deserialize($_[0])) },
    );
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::BatchResult - The result of map and parallel operations.

=head1 SYNOPSIS

    my $batch = $ctx->map(\@items, sub { ... });
    $batch->throw_if_error;
    my @results = $batch->get_results;

=head1 METHODS

=head2 all

Returns a list of items. Each item is a hash reference with C<index>, C<status> (C<SUCCEEDED>, C<FAILED> or C<STARTED>),
C<result> and C<error>.

=head2 get_results

Returns the results of succeeded items.

=head2 get_errors

Returns the errors of failed items.

=head2 throw_if_error

Dies with the error of the first failed item.

=head2 completion_reason

C<ALL_COMPLETED>, C<MIN_SUCCESSFUL_REACHED> or C<FAILURE_TOLERANCE_EXCEEDED>.

=head2 success_count, failure_count, started_count, total_count, has_failure

The counts of items.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
