BeforeDiscovery {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Queue.psm1" -Force
}

Describe 'Timer queue operations' {
    InModuleScope Reindex.Queue {
        BeforeEach {
            $client = @{ Endpoint = 'https://test.queue.core.windows.net'; AccessToken = 'test-token' }
            $message = @{ MessageId = 'id'; PopReceipt = 'a+b/='; DequeueCount = 5; EncodedText = 'e30=' }
        }

        It 'receives only one message with visibility longer than the function timeout' {
            Mock Invoke-RestMethod {
                [char] 0xFEFF + '<?xml version="1.0" encoding="utf-8"?><QueueMessagesList><QueueMessage><MessageId>id</MessageId><PopReceipt>receipt</PopReceipt><DequeueCount>2</DequeueCount><MessageText>e30=</MessageText></QueueMessage></QueueMessagesList>'
            }
            $result = Receive-ReindexQueueMessage -Client $client
            $result.DequeueCount | Should -Be 2
            $result.EncodedText | Should -Be 'e30='
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'GET' -and $Uri -like '*numofmessages=1&visibilitytimeout=600' -and
                $Headers.Authorization -eq 'Bearer test-token'
            }
        }

        It 'returns no work for an empty queue' {
            Mock Invoke-RestMethod { [xml] '<QueueMessagesList />' }
            Receive-ReindexQueueMessage -Client $client | Should -BeNullOrEmpty
        }

        It 'encodes the pop receipt when acknowledging a message' {
            Mock Invoke-RestMethod {}
            Remove-ReindexQueueMessage -Client $client -Message $message
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'DELETE' -and $Uri -like '*messages/id?popreceipt=a%2Bb%2F%3D'
            }
        }

        It 'never removes work when the poison copy fails' {
            Mock Invoke-RestMethod { throw 'Poison queue unavailable' } -ParameterFilter { $Method -eq 'POST' }
            Mock Invoke-RestMethod {} -ParameterFilter { $Method -eq 'DELETE' }
            { Move-ReindexQueueMessageToPoison -Client $client -Message $message } |
                Should -Throw '*Poison queue unavailable*'
            Should -Invoke Invoke-RestMethod -Times 0 -ParameterFilter { $Method -eq 'DELETE' }
        }

        It 'copies the original encoded message before deleting work' {
            $calls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-RestMethod { $calls.Add([string] $Method) }
            Move-ReindexQueueMessageToPoison -Client $client -Message $message
            $calls[0] | Should -Be 'POST'
            $calls[1] | Should -Be 'DELETE'
            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'POST' -and $Body -eq '<QueueMessage><MessageText>e30=</MessageText></QueueMessage>'
            }
        }
    }
}
