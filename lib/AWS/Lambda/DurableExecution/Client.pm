package AWS::Lambda::DurableExecution::Client;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use HTTP::Tiny;
use JSON::XS ();
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use POSIX qw(strftime);
use Time::HiRes ();
use AWS::Lambda::DurableExecution::Error;

my $JSON = JSON::XS->new->utf8->canonical;

# The API version of the durable execution APIs.
my $API_VERSION = '2025-12-01';

# Error codes that need the customer's action, so retrying never helps.
my %NON_RETRYABLE_ERROR_CODES = map { $_ => 1 } qw(
    KMSAccessDeniedException
    KMSDisabledException
    KMSInvalidStateException
    KMSNotFoundException
);

sub new {
    my $proto = shift;
    my $class = ref $proto || $proto;
    my %args;
    if (@_ == 1 && ref $_[0] eq 'HASH') {
        %args = %{$_[0]};
    } else {
        %args = @_;
    }

    my $region = $args{region} // $ENV{AWS_REGION} // $ENV{AWS_DEFAULT_REGION}
        // croak 'region is not found. set AWS_REGION environment value.';
    my $endpoint = $args{endpoint} // $ENV{AWS_ENDPOINT_URL_LAMBDA} // $ENV{AWS_ENDPOINT_URL}
        // _default_endpoint($region);
    $endpoint =~ s{/+$}{};
    my ($scheme, $host, $port) = $endpoint =~ m{^(https?)://([^/:]+)(?::(\d+))?$}
        or croak "invalid endpoint: $endpoint";

    my $version = $AWS::Lambda::VERSION // 'dev';
    my $self = bless +{
        region       => $region,
        service      => $args{service} // 'lambda',
        endpoint     => $endpoint,
        # HTTP::Tiny omits the default port from the Host header.
        host_header  => (defined $port && $port != ($scheme eq 'https' ? 443 : 80) ? "$host:$port" : $host),
        credentials  => $args{credentials}, # code ref that returns credentials
        max_attempts => $args{max_attempts} // 3,
        http         => $args{http} // HTTP::Tiny->new(
            agent   => "p5-aws-lambda/$version aws-durable-execution-sdk-perl/$version",
            timeout => $args{timeout} // 55,
            verify_SSL => 1,
        ),
    }, $class;
    return $self;
}

sub _default_endpoint {
    my $region = shift;
    my $suffix = $region =~ /^cn-/ ? 'amazonaws.com.cn' : 'amazonaws.com';
    return "https://lambda.$region.$suffix";
}

# CheckpointDurableExecution
# https://docs.aws.amazon.com/lambda/latest/api/API_CheckpointDurableExecution.html
sub checkpoint {
    my ($self, %args) = @_;
    my $arn = $args{durable_execution_arn} // croak 'durable_execution_arn is required';
    my $token = $args{checkpoint_token};
    if (!defined $token || $token eq '') {
        AWS::Lambda::DurableExecution::Error::Checkpoint->throw(
            message => 'Cannot checkpoint without a checkpoint token.',
        );
    }
    my $body = {
        CheckpointToken => $token,
        Updates         => $args{updates} // [],
    };
    # The idempotency token. It is reused across the retries of the same request,
    # so that the service can identify the checkpoint that it has already accepted.
    $body->{ClientToken} = $args{client_token} // _generate_client_token();
    return $self->_request(
        error_class => 'AWS::Lambda::DurableExecution::Error::Checkpoint',
        method      => 'POST',
        path        => "/$API_VERSION/durable-executions/" . _uri_escape($arn) . "/checkpoint",
        body        => $body,
    );
}

# GetDurableExecutionState
# https://docs.aws.amazon.com/lambda/latest/api/API_GetDurableExecutionState.html
sub get_execution_state {
    my ($self, %args) = @_;
    my $arn = $args{durable_execution_arn} // croak 'durable_execution_arn is required';
    my $token = $args{checkpoint_token};
    if (!defined $token || $token eq '') {
        AWS::Lambda::DurableExecution::Error::GetExecutionState->throw(
            message => 'Cannot get execution state without a checkpoint token.',
        );
    }
    my %query = (CheckpointToken => $token);
    $query{Marker} = $args{marker} if defined $args{marker} && $args{marker} ne '';
    $query{MaxItems} = $args{max_items} // 1000;
    return $self->_request(
        error_class => 'AWS::Lambda::DurableExecution::Error::GetExecutionState',
        method      => 'GET',
        path        => "/$API_VERSION/durable-executions/" . _uri_escape($arn) . "/state",
        query       => \%query,
    );
}

# SendDurableExecutionCallbackSuccess
# https://docs.aws.amazon.com/lambda/latest/api/API_SendDurableExecutionCallbackSuccess.html
sub send_callback_success {
    my ($self, %args) = @_;
    my $callback_id = $args{callback_id} // croak 'callback_id is required';
    return $self->_request(
        error_class  => 'AWS::Lambda::DurableExecution::Error::Invocation',
        method       => 'POST',
        path         => "/$API_VERSION/durable-execution-callbacks/" . _uri_escape($callback_id) . "/succeed",
        raw_body     => $args{result} // '',
        content_type => 'application/octet-stream',
    );
}

# SendDurableExecutionCallbackFailure
# https://docs.aws.amazon.com/lambda/latest/api/API_SendDurableExecutionCallbackFailure.html
sub send_callback_failure {
    my ($self, %args) = @_;
    my $callback_id = $args{callback_id} // croak 'callback_id is required';
    my $error = $args{error} // {};
    return $self->_request(
        error_class => 'AWS::Lambda::DurableExecution::Error::Invocation',
        method      => 'POST',
        path        => "/$API_VERSION/durable-execution-callbacks/" . _uri_escape($callback_id) . "/fail",
        body        => $error,
    );
}

# SendDurableExecutionCallbackHeartbeat
# https://docs.aws.amazon.com/lambda/latest/api/API_SendDurableExecutionCallbackHeartbeat.html
sub send_callback_heartbeat {
    my ($self, %args) = @_;
    my $callback_id = $args{callback_id} // croak 'callback_id is required';
    return $self->_request(
        error_class => 'AWS::Lambda::DurableExecution::Error::Invocation',
        method      => 'POST',
        path        => "/$API_VERSION/durable-execution-callbacks/" . _uri_escape($callback_id) . "/heartbeat",
    );
}

# a random UUID (version 4)
sub _generate_client_token {
    my @b = map { int rand 256 } 1..16;
    $b[6] = ($b[6] & 0x0f) | 0x40;
    $b[8] = ($b[8] & 0x3f) | 0x80;
    return sprintf '%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x', @b;
}

sub _request {
    my ($self, %args) = @_;
    my $error_class = $args{error_class};
    my $method = $args{method};
    my $path = $args{path};
    my $query = _canonical_query($args{query} // {});
    my $content = $args{raw_body} // (defined $args{body} ? $JSON->encode($args{body}) : '');
    utf8::encode($content) if utf8::is_utf8($content);
    my $url = $self->{endpoint} . $path . ($query ne '' ? "?$query" : '');

    my $max_attempts = $self->{max_attempts};
    my ($resp, $error_code, $error_message);
    for my $attempt (1..$max_attempts) {
        my $headers = $self->_sign(
            method       => $method,
            path         => $path,
            query        => $query,
            content      => $content,
            content_type => $args{content_type} // 'application/json',
        );
        delete $headers->{host}; # HTTP::Tiny sets the Host header by itself.
        $resp = $self->{http}->request($method, $url, {
            headers => $headers,
            (length $content ? (content => $content) : ()),
        });
        if ($resp->{success}) {
            my $body = $resp->{content};
            return {} unless defined $body && length $body;
            return $JSON->decode($body);
        }

        ($error_code, $error_message) = _parse_error($resp);
        my $status = $resp->{status};
        my $retryable = $status == 599 || $status >= 500 || $status == 429;
        $retryable = 0 if $NON_RETRYABLE_ERROR_CODES{$error_code // ''};
        last if !$retryable || $attempt == $max_attempts;

        # exponential backoff with full jitter
        my $delay = rand(0.1 * 2 ** ($attempt - 1));
        Time::HiRes::sleep($delay);
    }

    my $status = $resp->{status};
    $error_code //= '';
    $error_message //= $resp->{reason} // '';
    $error_class->throw(
        message     => "$method $path failed: $status $error_code: $error_message",
        status_code => $status,
        error_code  => $error_code,
        retryable   => _is_retryable($status, $error_code, $error_message),
    );
}

sub _is_retryable {
    my ($status, $error_code, $error_message) = @_;
    return 0 if $NON_RETRYABLE_ERROR_CODES{$error_code};
    if ($status >= 400 && $status < 500 && $status != 429) {
        # a stale token from a concurrent checkpoint. the next invocation will get a fresh token.
        return 1 if $error_code eq 'InvalidParameterValueException'
            && $error_message =~ /^Invalid checkpoint token/;
        return 0;
    }
    return 1;
}

sub _parse_error {
    my $resp = shift;
    my $code = $resp->{headers}{'x-amzn-errortype'};
    my $message;
    if (defined $resp->{content} && length $resp->{content}) {
        my $body = eval { $JSON->decode($resp->{content}) };
        if (ref $body eq 'HASH') {
            $code //= $body->{__type} // $body->{code} // $body->{Code};
            $message = $body->{message} // $body->{Message};
        } elsif ($resp->{status} == 599) {
            # HTTP::Tiny puts the internal error message into the content.
            $message = $resp->{content};
        }
    }
    if (defined $code) {
        $code =~ s/:.*$//;   # x-amzn-ErrorType may contain extra information after ':'
        $code =~ s/^.*#//;   # __type may contain the namespace
    }
    return ($code, $message);
}

sub _credentials {
    my $self = shift;
    if (my $provider = $self->{credentials}) {
        return ref $provider eq 'CODE' ? $provider->() : $provider;
    }
    return {
        access_key_id     => $ENV{AWS_ACCESS_KEY_ID},
        secret_access_key => $ENV{AWS_SECRET_ACCESS_KEY},
        session_token     => $ENV{AWS_SESSION_TOKEN},
    };
}

# AWS Signature Version 4
# https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html
sub _sign {
    my ($self, %args) = @_;
    my $cred = $self->_credentials;
    my $access_key = $cred->{access_key_id} // croak 'AWS_ACCESS_KEY_ID is not found';
    my $secret_key = $cred->{secret_access_key} // croak 'AWS_SECRET_ACCESS_KEY is not found';
    my $session_token = $cred->{session_token};

    my $now = $args{now} // time;
    my $amz_date = strftime('%Y%m%dT%H%M%SZ', gmtime($now));
    my $date = substr($amz_date, 0, 8);
    my $service = $self->{service};
    my $region = $self->{region};

    my %headers = (
        'host'       => $self->{host_header},
        'x-amz-date' => $amz_date,
    );
    $headers{'content-type'} = $args{content_type} if length $args{content};
    $headers{'x-amz-security-token'} = $session_token if defined $session_token && $session_token ne '';

    my @signed = sort keys %headers;
    my $canonical_headers = join '', map { "$_:" . _trim($headers{$_}) . "\n" } @signed;
    my $signed_headers = join ';', @signed;

    # Each path segment is URI-encoded twice for services other than Amazon S3.
    my $canonical_path = join '/', map { _uri_escape($_) } split m{/}, $args{path}, -1;
    my $canonical_request = join "\n",
        $args{method},
        $canonical_path,
        $args{query},
        $canonical_headers,
        $signed_headers,
        sha256_hex($args{content});

    my $scope = "$date/$region/$service/aws4_request";
    my $string_to_sign = join "\n",
        'AWS4-HMAC-SHA256',
        $amz_date,
        $scope,
        sha256_hex($canonical_request);

    my $k_date    = hmac_sha256($date, "AWS4$secret_key");
    my $k_region  = hmac_sha256($region, $k_date);
    my $k_service = hmac_sha256($service, $k_region);
    my $k_signing = hmac_sha256('aws4_request', $k_service);
    my $signature = hmac_sha256_hex($string_to_sign, $k_signing);

    $headers{authorization} = "AWS4-HMAC-SHA256 Credential=$access_key/$scope, "
        . "SignedHeaders=$signed_headers, Signature=$signature";
    return \%headers;
}

sub _trim {
    my $s = shift;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/ /g;
    return $s;
}

sub _uri_escape {
    my $s = shift;
    utf8::encode($s) if utf8::is_utf8($s);
    $s =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord($1))/ge;
    return $s;
}

sub _canonical_query {
    my $query = shift;
    return join '&', map { _uri_escape($_) . '=' . _uri_escape($query->{$_}) } sort keys %$query;
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Client - A minimal client of the AWS Lambda durable execution APIs.

=head1 SYNOPSIS

    use AWS::Lambda::DurableExecution::Client;

    my $client = AWS::Lambda::DurableExecution::Client->new;

    # complete a callback created by wait_for_callback or create_callback.
    $client->send_callback_success(
        callback_id => $callback_id,
        result      => '{"approved":true}',
    );

    $client->send_callback_failure(
        callback_id => $callback_id,
        error       => {
            ErrorType    => 'Rejected',
            ErrorMessage => 'the request was rejected',
        },
    );

    $client->send_callback_heartbeat(callback_id => $callback_id);

=head1 DESCRIPTION

This module calls the AWS Lambda durable execution APIs with AWS Signature Version 4.
It reads the credentials from C<AWS_ACCESS_KEY_ID>, C<AWS_SECRET_ACCESS_KEY> and C<AWS_SESSION_TOKEN>,
and the region from C<AWS_REGION>. Lambda sets these environment values in the execution environment.
You can override the endpoint with C<AWS_ENDPOINT_URL_LAMBDA>.

L<AWS::Lambda::DurableExecution> uses this client to call C<CheckpointDurableExecution> and C<GetDurableExecutionState>.

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
