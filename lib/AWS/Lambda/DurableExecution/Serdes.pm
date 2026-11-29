package AWS::Lambda::DurableExecution::Serdes;
use 5.026000;
use utf8;
use strict;
use warnings;
use Carp qw(croak);
use JSON::XS ();
use Scalar::Util qw(blessed);

# The serializer/deserializer of operation results.
# A serdes is an object or a hash reference that has serialize and deserialize.

my $JSON = JSON::XS->new->allow_nonref->canonical;

sub new {
    my ($class, %args) = @_;
    return bless {
        serialize   => $args{serialize}   // croak('serialize is required'),
        deserialize => $args{deserialize} // croak('deserialize is required'),
    }, $class;
}

sub serialize {
    my ($self, $value) = @_;
    return $self->{serialize}->($value);
}

sub deserialize {
    my ($self, $data) = @_;
    return $self->{deserialize}->($data);
}

# The default serdes. It serializes values into JSON text.
my $json_serdes = __PACKAGE__->new(
    serialize   => sub { $JSON->encode($_[0]) },
    deserialize => sub { defined $_[0] ? $JSON->decode($_[0]) : undef },
);
sub json { $json_serdes }

# It passes through strings as they are.
my $pass_through_serdes = __PACKAGE__->new(
    serialize   => sub { $_[0] },
    deserialize => sub { $_[0] },
);
sub pass_through { $pass_through_serdes }

# Wrap a hash reference into a serdes object.
sub coerce {
    my ($class, $serdes, $default) = @_;
    return $default unless defined $serdes;
    return $serdes if blessed $serdes && $serdes->can('serialize') && $serdes->can('deserialize');
    if (ref $serdes eq 'HASH') {
        return $class->new(%$serdes);
    }
    croak 'serdes must be an object or a hash reference that has serialize and deserialize';
}

1;
__END__

=encoding utf-8

=head1 NAME

AWS::Lambda::DurableExecution::Serdes - Serializers of operation results.

=head1 SYNOPSIS

    # the results are serialized as JSON by default.
    my $result = $ctx->step('fetch', sub { +{ foo => 'bar' } });

    # you can use your own serializer.
    use Storable qw(nfreeze thaw);
    use MIME::Base64 qw(encode_base64 decode_base64);
    my $result = $ctx->step('fetch', sub { ... }, {
        serdes => {
            serialize   => sub { encode_base64(nfreeze($_[0]), '') },
            deserialize => sub { thaw(decode_base64($_[0])) },
        },
    });

=head1 DESCRIPTION

The results of durable operations are checkpointed as strings.
A serdes converts the results into strings and back.

The serialized value must be a string of characters (not bytes).

=head1 LICENSE

The MIT License (MIT)

Copyright (C) ICHINOSE Shogo.

=head1 AUTHOR

ICHINOSE Shogo E<lt>shogo82148@gmail.comE<gt>

=cut
