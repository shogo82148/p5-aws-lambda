use strict;
use Test::More 0.98;

use_ok $_ for qw(
    AWS::Lambda
    AWS::Lambda::AL
    AWS::Lambda::AL2
    AWS::Lambda::AL2023
    AWS::Lambda::Bootstrap
    AWS::Lambda::Context
    AWS::Lambda::PSGI
    AWS::Lambda::DurableExecution
    AWS::Lambda::DurableExecution::BatchResult
    AWS::Lambda::DurableExecution::Callback
    AWS::Lambda::DurableExecution::Client
    AWS::Lambda::DurableExecution::Context
    AWS::Lambda::DurableExecution::Error
    AWS::Lambda::DurableExecution::Retry
    AWS::Lambda::DurableExecution::Serdes
    AWS::Lambda::DurableExecution::State
);

done_testing;

